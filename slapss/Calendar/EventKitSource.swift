//
//  EventKitSource.swift
//  slapss
//
//  Reads calendar events and reminders from macOS Calendar/Reminders via
//  EventKit. All `EKEventStore` ownership, queries, reminder saves, and
//  `EKEventStoreChanged` observation live inside `EventKitWorker`, a dedicated
//  Swift actor backed by a custom `DispatchSerialQueue` executor, so blocking
//  EventKit XPC calls never run on `@MainActor` or starve the Swift cooperative
//  thread pool.
//

import CoreGraphics
import Dispatch
import EventKit
import Foundation

/// Coordinated result of a single EventKit poll: authorization states, calendar
/// catalog, and (optionally) filtered events fetched with a single
/// `store.calendars(for: .event)` query.
nonisolated struct EventKitPollSnapshot: Sendable {
    let accessState: EventKitSource.AccessState
    let reminderAccessState: EventKitSource.AccessState
    let calendars: [EventKitCalendar]
    let events: [MeetingEvent]
}

/// Abstraction over `EventKitWorker` so unit/integration tests can inject a
/// slow stub without `@unchecked Sendable` wrappers.
nonisolated protocol EventKitBackend: Sendable {
    func authorizationStates() async -> (event: EventKitSource.AccessState, reminder: EventKitSource.AccessState)
    func requestAccess() async -> EventKitSource.AccessState
    func requestReminderAccess() async -> EventKitSource.AccessState
    func ensureChangeObserver(onChange: @escaping @Sendable () -> Void) async
    func fetchPollSnapshot(
        enabledCalendarIdentifiers: Set<String>,
        horizon: TimeInterval,
        includeEvents: Bool
    ) async -> EventKitPollSnapshot?
    func fetchTodayReminders() async -> [MeetingEvent]
    func completeReminder(meetingEventID: String) async throws
}

/// Dedicated Swift actor owning `EKEventStore` on a custom `DispatchSerialQueue`
/// executor. Bridges all non-`Sendable` EventKit reference types (`EKCalendar`,
/// `EKEvent`, `EKReminder`) into immutable `Sendable` value types before
/// returning across the actor boundary.
actor EventKitWorker: EventKitBackend {
    private let executorQueue = DispatchSerialQueue(
        label: "com.cancetin.slapss.eventkit-worker",
        qos: .userInitiated
    )

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        executorQueue.asUnownedSerialExecutor()
    }

    /// Lazily constructed inside the actor so even `EKEventStore()` setup runs
    /// on `executorQueue` rather than `@MainActor`.
    private var cachedStore: EKEventStore?
    private var changeObserver: NSObjectProtocol?

    private var store: EKEventStore {
        if let cachedStore { return cachedStore }
        let created = EKEventStore()
        cachedStore = created
        return created
    }

    deinit {
        if let changeObserver {
            NotificationCenter.default.removeObserver(changeObserver)
        }
    }

    // MARK: - Permissions

    func authorizationStates() -> (event: EventKitSource.AccessState, reminder: EventKitSource.AccessState) {
        (
            event: Self.currentAccessState(for: .event),
            reminder: Self.currentAccessState(for: .reminder)
        )
    }

    func requestAccess() async -> EventKitSource.AccessState {
        do {
            if #available(macOS 14.0, *) {
                _ = try await store.requestFullAccessToEvents()
            } else {
                _ = try await store.requestAccess(to: .event)
            }
        } catch {
            // Treat any error as denial — user can re-grant in System Settings.
            return .denied
        }
        return Self.currentAccessState(for: .event)
    }

    func requestReminderAccess() async -> EventKitSource.AccessState {
        do {
            if #available(macOS 14.0, *) {
                _ = try await store.requestFullAccessToReminders()
            } else {
                _ = try await store.requestAccess(to: .reminder)
            }
        } catch {
            return .denied
        }
        return Self.currentAccessState(for: .reminder)
    }

    func ensureChangeObserver(onChange: @escaping @Sendable () -> Void) {
        guard changeObserver == nil else { return }
        changeObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged,
            object: store,
            queue: nil
        ) { _ in
            onChange()
        }
    }

    // MARK: - Fetch

    /// Returns authorization states, sorted `EventKitCalendar` snapshots, and
    /// (when `includeEvents` is true) filtered `MeetingEvent` values in one
    /// coordinated call, invoking `store.calendars(for: .event)` at most once.
    /// Returns `nil` immediately if the calling task was cancelled while queued.
    func fetchPollSnapshot(
        enabledCalendarIdentifiers: Set<String>,
        horizon: TimeInterval,
        includeEvents: Bool
    ) -> EventKitPollSnapshot? {
        guard !Task.isCancelled else { return nil }

        let eventAccess = Self.currentAccessState(for: .event)
        let reminderAccess = Self.currentAccessState(for: .reminder)

        guard eventAccess == .granted else {
            return EventKitPollSnapshot(
                accessState: eventAccess,
                reminderAccessState: reminderAccess,
                calendars: [],
                events: []
            )
        }

        let rawCalendars = store.calendars(for: .event)
        let sortedCalendars = rawCalendars
            .sorted { $0.title.localizedCompare($1.title) == .orderedAscending }
            .map(Self.toEventKitCalendar)

        guard includeEvents else {
            return EventKitPollSnapshot(
                accessState: eventAccess,
                reminderAccessState: reminderAccess,
                calendars: sortedCalendars,
                events: []
            )
        }

        guard !Task.isCancelled else { return nil }

        let now = Date()
        let queryStart = Calendar.current.startOfDay(for: now)
        let end = now.addingTimeInterval(horizon)

        let filterCalendars: [EKCalendar]?
        if enabledCalendarIdentifiers.isEmpty {
            filterCalendars = nil // means "all" in EventKit's predicate
        } else {
            let matched = rawCalendars.filter {
                enabledCalendarIdentifiers.contains($0.calendarIdentifier)
            }
            if matched.isEmpty {
                return EventKitPollSnapshot(
                    accessState: eventAccess,
                    reminderAccessState: reminderAccess,
                    calendars: sortedCalendars,
                    events: []
                )
            }
            filterCalendars = matched
        }

        let predicate = store.predicateForEvents(withStart: queryStart, end: end, calendars: filterCalendars)
        let rawEvents = store.events(matching: predicate)

        let events = rawEvents
            .filter { !$0.isAllDay }
            .map(Self.toMeetingEvent)
            .sorted { $0.startDate < $1.startDate }

        return EventKitPollSnapshot(
            accessState: eventAccess,
            reminderAccessState: reminderAccess,
            calendars: sortedCalendars,
            events: events
        )
    }

    /// Returns today's incomplete reminders that have a due date, mapped to
    /// `MeetingEvent` inside the EventKit callback so non-`Sendable`
    /// `EKReminder` objects never cross the continuation or actor boundary.
    func fetchTodayReminders() async -> [MeetingEvent] {
        guard !Task.isCancelled else { return [] }
        guard Self.currentAccessState(for: .reminder) == .granted else { return [] }

        let cal = Calendar.current
        let now = Date()
        let dayStart = cal.startOfDay(for: now)
        guard let dayEnd = cal.date(byAdding: .day, value: 1, to: dayStart) else { return [] }

        let predicate = store.predicateForIncompleteReminders(
            withDueDateStarting: dayStart,
            ending: dayEnd,
            calendars: nil
        )
        return await withCheckedContinuation { cont in
            store.fetchReminders(matching: predicate) { reminders in
                let mapped = (reminders ?? [])
                    .compactMap { Self.toMeetingEvent($0) }
                    .sorted { $0.startDate < $1.startDate }
                cont.resume(returning: mapped)
            }
        }
    }

    // MARK: - Reminder completion

    /// Marks an EKReminder as completed and saves it to the store on the
    /// worker's serial queue. The `meetingEventID` must have the `"reminder:"`
    /// prefix set by `toMeetingEvent(_:EKReminder)`. No-op if the ID can't be
    /// resolved.
    func completeReminder(meetingEventID: String) throws {
        let prefix = "reminder:"
        guard meetingEventID.hasPrefix(prefix) else { return }
        let itemID = String(meetingEventID.dropFirst(prefix.count))
        guard let item = store.calendarItem(withIdentifier: itemID) as? EKReminder else { return }
        item.isCompleted = true
        try store.save(item, commit: true)
    }

    // MARK: - Value conversions

    nonisolated private static func currentAccessState(for entityType: EKEntityType) -> EventKitSource.AccessState {
        switch EKEventStore.authorizationStatus(for: entityType) {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        case .fullAccess, .writeOnly, .authorized: return .granted
        @unknown default: return .denied
        }
    }

    nonisolated private static func toEventKitCalendar(_ calendar: EKCalendar) -> EventKitCalendar {
        EventKitCalendar(
            id: calendar.calendarIdentifier,
            title: calendar.title,
            sourceIdentifier: calendar.source?.sourceIdentifier ?? "",
            sourceTitle: calendar.source?.title ?? "",
            color: colorRGBA(from: calendar.cgColor)
        )
    }

    /// EKReminder → MeetingEvent. Reminders without a due date return nil so
    /// they don't pollute the timeline.
    nonisolated private static func toMeetingEvent(_ rem: EKReminder) -> MeetingEvent? {
        guard let due = resolveDueDate(rem) else { return nil }
        let id = "reminder:\(rem.calendarItemIdentifier)"
        return MeetingEvent(
            id: id,
            title: rem.title ?? "(Untitled reminder)",
            // Reminders are an instant in time. Equal start/end keeps them
            // out of "active" windows in the menu bar logic.
            startDate: due,
            endDate: due,
            location: nil,
            rawDetails: rem.notes ?? "",
            calendarTitle: rem.calendar?.title ?? "Reminders",
            calendarColor: colorRGBA(from: rem.calendar?.cgColor),
            source: .eventKit,
            attendees: [],
            kind: .reminder
        )
    }

    /// Reminders with hour/minute set get exact times; date-only reminders
    /// fall back to 09:00 — Apple Reminders' own default reminder time —
    /// so they sort sensibly into the "morning" of the timeline.
    nonisolated private static func resolveDueDate(_ rem: EKReminder) -> Date? {
        guard let comps = rem.dueDateComponents else { return nil }
        let cal = Calendar.current
        if let exact = cal.date(from: comps), comps.hour != nil || comps.minute != nil {
            return exact
        }
        // Date-only: re-anchor to 09:00 of the same calendar day.
        var anchored = comps
        anchored.hour = 9
        anchored.minute = 0
        return cal.date(from: anchored)
    }

    nonisolated private static func toMeetingEvent(_ ek: EKEvent) -> MeetingEvent {
        let details = [ek.notes, ek.location, ek.url?.absoluteString]
            .compactMap { $0 }
            .joined(separator: "\n")

        let attendees: [String] = (ek.attendees ?? []).compactMap { participant in
            // Prefer display name, fall back to URL (mailto:foo@bar) parsing.
            if let name = participant.name, !name.isEmpty { return name }
            let raw = participant.url.absoluteString
                .replacingOccurrences(of: "mailto:", with: "")
            return raw.isEmpty ? nil : raw
        }

        // EventKit hands every occurrence of a recurring event the SAME
        // `eventIdentifier` — today's stand-up and tomorrow's are
        // indistinguishable by identifier alone. Everything keyed by
        // `MeetingEvent.id` (dismissedIDs, snoozeUntil, menuBarMutedIDs, the
        // scheduler's effective-start cache) would then treat the whole series
        // as one item, so dismissing a single occurrence silently suppressed
        // the overlay for every future one while the menu-bar countdown — which
        // reads the aggregator directly and knows nothing about dismissal —
        // kept looking perfectly healthy.
        //
        // Qualify the id with the occurrence's start time. A detached instance
        // moved to a new time correctly becomes a new id, which is what we
        // want: it's a different slot and deserves its own alert.
        let occurrenceStamp = Int(ek.startDate.timeIntervalSince1970.rounded())

        return MeetingEvent(
            id: "ek:\(ek.eventIdentifier ?? UUID().uuidString)#\(occurrenceStamp)",
            title: ek.title ?? "(Untitled)",
            startDate: ek.startDate,
            endDate: ek.endDate,
            location: ek.location,
            rawDetails: details,
            calendarTitle: ek.calendar.title,
            calendarColor: colorRGBA(from: ek.calendar.cgColor),
            calendarID: ek.calendar.calendarIdentifier,
            source: .eventKit,
            attendees: attendees,
            rsvp: rsvp(for: ek),
            iCalUID: ek.calendarItemExternalIdentifier
        )
    }

    /// The signed-in user's RSVP for an event. EventKit exposes this via the
    /// attendee flagged `isCurrentUser`. Events with no such attendee (local
    /// calendars, personal events, events you organize) return `.unknown`,
    /// which the overlay filter always fires.
    nonisolated private static func rsvp(for ek: EKEvent) -> MeetingEvent.RSVP {
        guard let me = ek.attendees?.first(where: { $0.isCurrentUser }) else {
            return .unknown
        }
        switch me.participantStatus {
        case .accepted:  return .accepted
        case .tentative: return .tentative
        case .declined:  return .declined
        case .pending:   return .needsAction
        default:         return .unknown
        }
    }

    nonisolated private static func colorRGBA(from cgColor: CGColor?) -> MeetingEvent.ColorRGBA? {
        guard let cgColor else { return nil }
        let resolved: CGColor
        if let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
           let converted = cgColor.converted(to: sRGB, intent: .defaultIntent, options: nil) {
            resolved = converted
        } else {
            resolved = cgColor
        }
        guard let components = resolved.components else { return nil }
        if components.count >= 3 {
            let alpha = components.count >= 4 ? components[3] : 1.0
            return MeetingEvent.ColorRGBA(
                red: Double(components[0]),
                green: Double(components[1]),
                blue: Double(components[2]),
                alpha: Double(alpha)
            )
        } else if components.count >= 2 {
            let gray = Double(components[0])
            return MeetingEvent.ColorRGBA(
                red: gray,
                green: gray,
                blue: gray,
                alpha: Double(components[1])
            )
        }
        return nil
    }
}

@MainActor
final class EventKitSource {
    nonisolated enum AccessState: Equatable, Sendable {
        case notDetermined
        case denied
        case restricted
        case granted
    }

    private let backend: any EventKitBackend

    /// Set of EventKit calendar identifiers the user opted into. Empty = all.
    var enabledCalendarIdentifiers: Set<String> = []

    /// Called on `@MainActor` when the underlying store reports a change so the
    /// aggregator can re-fetch.
    var onChange: (() -> Void)?

    init(backend: any EventKitBackend = EventKitWorker()) {
        self.backend = backend
    }

    // MARK: - Permissions

    func authorizationStates() async -> (event: AccessState, reminder: AccessState) {
        await backend.authorizationStates()
    }

    /// Requests full read access for calendar events.
    func requestAccess() async -> AccessState {
        let state = await backend.requestAccess()
        if state == .granted {
            await ensureChangeObserver()
        }
        return state
    }

    /// Companion to `requestAccess()` for the reminders scope.
    func requestReminderAccess() async -> AccessState {
        let state = await backend.requestReminderAccess()
        if state == .granted {
            // Either scope being granted is enough to wire up the change
            // observer — `EKEventStoreChanged` fires for both event and reminder
            // mutations once the store is being used.
            await ensureChangeObserver()
        }
        return state
    }

    /// Idempotently registers the `EKEventStoreChanged` observer inside the
    /// worker actor and forwards notifications to `onChange` on `@MainActor`.
    func ensureChangeObserver() async {
        await backend.ensureChangeObserver { [weak self] in
            Task { @MainActor [weak self] in
                self?.onChange?()
            }
        }
    }

    // MARK: - Fetch

    /// Returns authorization states, sorted calendar catalog, and (optionally)
    /// filtered events from start-of-today to `now + horizon` in a single
    /// coordinated actor call.
    func fetchPollSnapshot(
        horizon: TimeInterval = 24 * 3600,
        includeEvents: Bool = true
    ) async -> EventKitPollSnapshot? {
        let identifiers = enabledCalendarIdentifiers
        return await backend.fetchPollSnapshot(
            enabledCalendarIdentifiers: identifiers,
            horizon: horizon,
            includeEvents: includeEvents
        )
    }

    /// Returns today's incomplete reminders that have a due date, mapped to
    /// `MeetingEvent` with `kind == .reminder`.
    func fetchTodayReminders() async -> [MeetingEvent] {
        await backend.fetchTodayReminders()
    }

    // MARK: - Reminder completion

    /// Marks an EKReminder as completed and saves it off `@MainActor`.
    func completeReminder(meetingEventID: String) async throws {
        try await backend.completeReminder(meetingEventID: meetingEventID)
    }
}
