//
//  EventKitConcurrencyTests.swift
//  slapss
//
//  Debug-only concurrency benchmark and regression suite verifying that:
//    1. `@MainActor` stays unblocked during a 2-second blocking EventKit call.
//    2. `performRefresh()` runs Graph and Google fetches concurrently without
//       waiting for EventKit.
//    3. `AlertScheduler.completeReminder(_:)` dismisses immediately before a
//       slow EventKit save finishes.
//    4. Overlapping 30-second poll ticks cancel stale tasks, coalesce queued
//       polls without leaking a backlog, and never publish out-of-order
//       snapshots.
//    5. `EKEventStoreChanged` notifications forward to `@MainActor`.
//
//  Run from a Debug build with `-SlapssRunEventKitTests`.
//

#if DEBUG

import Combine
import Darwin
import Dispatch
import Foundation

/// Slow stub conforming to `EventKitBackend` on a dedicated `DispatchSerialQueue`
/// executor to simulate blocking EventKit XPC calls under sync contention.
private actor SlowEventKitStub: EventKitBackend {
    private let executorQueue = DispatchSerialQueue(
        label: "com.cancetin.slapss.eventkit-stub",
        qos: .userInitiated
    )

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        executorQueue.asUnownedSerialExecutor()
    }

    private let pollBlockDuration: TimeInterval
    private let saveBlockDuration: TimeInterval
    private let pollResponses: [[MeetingEvent]]
    private let calendars: [EventKitCalendar]

    private(set) var fetchCallCount = 0
    private(set) var completedReminderIDs: [String] = []
    private(set) var lastSaveCompletedAt: Date?
    private var onChangeHandler: (@Sendable () -> Void)?

    init(
        pollBlockDuration: TimeInterval = 0,
        saveBlockDuration: TimeInterval = 0,
        pollResponses: [[MeetingEvent]] = [[]],
        calendars: [EventKitCalendar] = [
            EventKitCalendar(
                id: "cal-work",
                title: "Work",
                sourceIdentifier: "src-1",
                sourceTitle: "iCloud",
                color: MeetingEvent.ColorRGBA(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0)
            )
        ]
    ) {
        self.pollBlockDuration = pollBlockDuration
        self.saveBlockDuration = saveBlockDuration
        self.pollResponses = pollResponses
        self.calendars = calendars
    }

    func authorizationStates() -> (event: EventKitSource.AccessState, reminder: EventKitSource.AccessState) {
        (.granted, .granted)
    }

    func requestAccess() -> EventKitSource.AccessState {
        .granted
    }

    func requestReminderAccess() -> EventKitSource.AccessState {
        .granted
    }

    func ensureChangeObserver(onChange: @escaping @Sendable () -> Void) {
        onChangeHandler = onChange
    }

    func simulateStoreChanged() {
        onChangeHandler?()
    }

    func fetchPollSnapshot(
        enabledCalendarIdentifiers: Set<String>,
        horizon: TimeInterval,
        includeEvents: Bool
    ) -> EventKitPollSnapshot? {
        guard !Task.isCancelled else { return nil }
        let callIndex = fetchCallCount
        fetchCallCount += 1

        if pollBlockDuration > 0 {
            Thread.sleep(forTimeInterval: pollBlockDuration)
        }

        let events: [MeetingEvent]
        if includeEvents && !pollResponses.isEmpty {
            events = pollResponses[min(callIndex, pollResponses.count - 1)]
        } else {
            events = []
        }

        return EventKitPollSnapshot(
            accessState: .granted,
            reminderAccessState: .granted,
            calendars: calendars,
            events: events
        )
    }

    func fetchTodayReminders() -> [MeetingEvent] {
        []
    }

    func completeReminder(meetingEventID: String) throws {
        if saveBlockDuration > 0 {
            Thread.sleep(forTimeInterval: saveBlockDuration)
        }
        completedReminderIDs.append(meetingEventID)
        lastSaveCompletedAt = Date()
    }
}

@MainActor
private final class PublishedSnapshotRecorder {
    var snapshots: [[String]] = []
}

@MainActor
enum EventKitConcurrencyTests {
    static var isRequested: Bool {
        CommandLine.arguments.contains("-SlapssRunEventKitTests")
    }

    static func runIfRequested() {
        guard isRequested else { return }
        Task { @MainActor in
            let passed = await runAll()
            print("SLAPSS_EVENTKIT_TESTS \(passed ? "PASSED" : "FAILED")")
            Darwin.exit(passed ? 0 : 1)
        }
    }

    static func runAll() async -> Bool {
        do {
            try await testMainActorUnblockedAndConcurrentFetches()
            try await testReminderDismissesBeforeSlowSaveCompletes()
            try await testOverlappingPollsCancelCoalesceAndPreserveOrder()
            try await testStoreChangeNotificationForwardsToMainActor()
            return true
        } catch {
            fputs("EventKitConcurrencyTests failed: \(error)\n", stderr)
            return false
        }
    }

    private struct AssertionFailure: Error, CustomStringConvertible {
        let description: String
    }

    private static func assertCondition(_ condition: Bool, _ message: String) throws {
        guard condition else { throw AssertionFailure(description: message) }
    }

    private static func makeEvent(
        id: String,
        title: String,
        source: MeetingEvent.Source,
        kind: MeetingEvent.Kind = .meeting
    ) -> MeetingEvent {
        let now = Date()
        return MeetingEvent(
            id: id,
            title: title,
            startDate: now.addingTimeInterval(600),
            endDate: now.addingTimeInterval(kind == .reminder ? 600 : 2400),
            location: nil,
            rawDetails: "",
            calendarTitle: "Test",
            calendarColor: nil,
            source: source,
            attendees: [],
            kind: kind
        )
    }

    /// Verifies that a 2-second blocking EventKit call does not block `@MainActor`
    /// and does not delay Graph or Google fetches in `performRefresh()`.
    private static func testMainActorUnblockedAndConcurrentFetches() async throws {
        let ekEvent = makeEvent(id: "ek:slow#1", title: "EventKit Sync", source: .eventKit)
        let graphEvent = makeEvent(id: "graph:1", title: "Graph Sync", source: .graph)
        let googleEvent = makeEvent(id: "google:1", title: "Google Sync", source: .google)

        let stub = SlowEventKitStub(pollBlockDuration: 2.0, pollResponses: [[ekEvent]])
        let source = EventKitSource(backend: stub)

        let start = Date()
        var graphFinishedElapsed: TimeInterval?
        var googleFinishedElapsed: TimeInterval?

        let aggregator = CalendarAggregator(
            eventKit: source,
            graphFetcher: { _ in
                try? await Task.sleep(for: .milliseconds(50))
                graphFinishedElapsed = Date().timeIntervalSince(start)
                return [graphEvent]
            },
            googleFetcher: { _ in
                try? await Task.sleep(for: .milliseconds(50))
                googleFinishedElapsed = Date().timeIntervalSince(start)
                return [googleEvent]
            }
        )

        aggregator.triggerRefreshForTesting()

        // Measure MainActor responsiveness while EventKit is blocked for 2 seconds.
        let heartbeatStart = Date()
        try? await Task.sleep(for: .milliseconds(50))
        let heartbeatElapsed = Date().timeIntervalSince(heartbeatStart)
        try assertCondition(heartbeatElapsed < 0.5, "MainActor stalled during slow EventKit call (\(heartbeatElapsed)s)")

        // Wait briefly for fast network fetches to finish while EventKit is still blocked.
        try? await Task.sleep(for: .milliseconds(250))
        try assertCondition(
            (graphFinishedElapsed ?? 99) < 0.5,
            "Graph fetch waited on EventKit (\(String(describing: graphFinishedElapsed))s)"
        )
        try assertCondition(
            (googleFinishedElapsed ?? 99) < 0.5,
            "Google fetch waited on EventKit (\(String(describing: googleFinishedElapsed))s)"
        )

        await aggregator.waitForRefreshCompletionForTesting()
        let ids = Set(aggregator.upcomingMeetings.map(\.id))
        try assertCondition(ids == [ekEvent.id, graphEvent.id, googleEvent.id], "Expected merged events, got \(ids)")
    }

    /// Verifies that `AlertScheduler.completeReminder(_:)` returns and dismisses
    /// immediately while the slow EventKit save persists in the background.
    private static func testReminderDismissesBeforeSlowSaveCompletes() async throws {
        let stub = SlowEventKitStub(saveBlockDuration: 2.0)
        let source = EventKitSource(backend: stub)
        let aggregator = CalendarAggregator(eventKit: source)
        let settings = AppSettings()
        let lm = LocalizationManager()
        let scheduler = AlertScheduler()
        scheduler.attach(aggregator: aggregator, settings: settings, lm: lm)

        let reminder = makeEvent(id: "reminder:abc", title: "Pay invoice", source: .eventKit, kind: .reminder)
        let start = Date()
        scheduler.completeReminder(reminder)
        let dismissCompletedAt = Date()
        let dismissElapsed = dismissCompletedAt.timeIntervalSince(start)

        try assertCondition(dismissElapsed < 0.1, "completeReminder blocked MainActor for \(dismissElapsed)s")

        try? await Task.sleep(for: .milliseconds(2300))
        let completedAfter = await stub.completedReminderIDs
        let saveCompletedAt = await stub.lastSaveCompletedAt
        try assertCondition(completedAfter == [reminder.id], "Expected reminder save to complete, got \(completedAfter)")
        try assertCondition(
            (saveCompletedAt?.timeIntervalSince(dismissCompletedAt) ?? 0) >= 1.5,
            "Expected dismiss to finish well before slow EventKit save completed"
        )
    }

    /// Verifies that overlapping 30-second poll ticks cancel stale tasks,
    /// coalesce into a single follow-up poll, and never publish out-of-order
    /// snapshots.
    private static func testOverlappingPollsCancelCoalesceAndPreserveOrder() async throws {
        let staleEvent = makeEvent(id: "ek:stale#1", title: "Stale Snapshot", source: .eventKit)
        let freshEvent = makeEvent(id: "ek:fresh#2", title: "Fresh Snapshot", source: .eventKit)

        let stub = SlowEventKitStub(
            pollBlockDuration: 0.4,
            pollResponses: [[staleEvent], [freshEvent]]
        )
        let source = EventKitSource(backend: stub)
        let aggregator = CalendarAggregator(eventKit: source)

        let recorder = PublishedSnapshotRecorder()
        let cancellable = aggregator.$upcomingMeetings
            .dropFirst()
            .sink { meetings in
                MainActor.assumeIsolated {
                    recorder.snapshots.append(meetings.map(\.id))
                }
            }
        defer { cancellable.cancel() }

        // Tick 1 starts blocking on the stub's DispatchSerialQueue.
        aggregator.triggerEventKitPollForTesting()
        try? await Task.sleep(for: .milliseconds(50))

        // Overlapping ticks 2, 3, and 4 arrive while tick 1 is still blocked.
        aggregator.triggerEventKitPollForTesting()
        aggregator.triggerEventKitPollForTesting()
        aggregator.triggerEventKitPollForTesting()

        await aggregator.waitForEventKitPollCompletionForTesting()

        let callCount = await stub.fetchCallCount
        try assertCondition(callCount == 2, "Expected 2 total EventKit fetches (initial + 1 coalesced), got \(callCount)")
        try assertCondition(
            !recorder.snapshots.contains([staleEvent.id]),
            "Stale snapshot was published out of order: \(recorder.snapshots)"
        )
        try assertCondition(
            aggregator.upcomingMeetings.map(\.id) == [freshEvent.id],
            "Expected fresh snapshot to be published, got \(aggregator.upcomingMeetings.map(\.id))"
        )
    }

    /// Verifies that `EKEventStoreChanged` notifications from the worker actor
    /// are delivered to `EventKitSource.onChange` on `@MainActor`.
    private static func testStoreChangeNotificationForwardsToMainActor() async throws {
        let stub = SlowEventKitStub()
        let source = EventKitSource(backend: stub)

        var receivedOnMainThread = false
        source.onChange = {
            receivedOnMainThread = Thread.isMainThread
        }

        await source.ensureChangeObserver()
        await stub.simulateStoreChanged()
        try? await Task.sleep(for: .milliseconds(50))

        try assertCondition(receivedOnMainThread, "onChange did not fire on MainActor")
    }
}

#endif
