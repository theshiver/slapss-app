//
//  GraphSource.swift
//  slapss
//
//  Calendar source backed by Microsoft Graph. Mirrors EventKitSource's shape
//  so the aggregator can treat them interchangeably.
//
//  Polling strategy: fetch every 2 minutes via a Timer. Graph supports webhook
//  subscriptions for real-time updates but those require a public HTTPS
//  endpoint, which a sandboxed local app can't expose, so polling staleness is
//  the trade we accept.
//
//  Threading: @MainActor — all state mutations and user-facing properties live
//  on the main actor. Network I/O happens via async/await which hops off and
//  back on its own.
//

import Combine
import Foundation

@MainActor
final class GraphSource: ObservableObject {
    enum SignInState: Equatable {
        case signedOut
        case signingIn
        case signedIn(displayName: String?)
        case error(String)
    }

    @Published private(set) var state: SignInState = .signedOut
    @Published private(set) var availableCalendars: [GraphTypes.Calendar] = []

    /// Set of Graph calendar IDs the user opted into. Empty = all.
    var enabledCalendarIDs: Set<String> = []

    /// Called when the underlying source has new data — aggregator subscribes.
    var onChange: (() -> Void)?

    private let msal: MSALClient
    private let urlSession: URLSession
    private var pollTimer: Timer?

    private static let maxConcurrentCalendarRequests = 4

    private static let graphBase: URL = {
        guard let url = URL(string: "https://graph.microsoft.com/v1.0") else {
            fatalError("GraphSource: graphBase URL is malformed — compile-time programming error")
        }
        return url
    }()

    init() {
        self.msal = MSALClient()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.waitsForConnectivity = false
        self.urlSession = URLSession(configuration: config)

        // If MSAL already has a cached account from a previous session, restore.
        if msal.isConfigured && msal.isSignedIn {
            Task { await self.completeSignIn() }
        }
    }

    deinit {
        pollTimer?.invalidate()
    }

    var isConfigured: Bool { msal.isConfigured }

    // MARK: - Sign-in lifecycle

    func signIn() async {
        guard msal.isConfigured else {
            state = .error("Microsoft sign-in isn't configured. See AZURE_SETUP.md.")
            return
        }
        state = .signingIn
        do {
            try await msal.signIn()
            await completeSignIn()
        } catch {
            let typed = MSALClient.classify(error)
            state = .error(typed.localizedDescription)
        }
    }

    func signOut() async {
        try? await msal.signOut()
        state = .signedOut
        availableCalendars = []
        pollTimer?.invalidate()
        pollTimer = nil
        onChange?()
    }

    private func completeSignIn() async {
        state = .signedIn(displayName: msal.account?.username)
        await refreshCalendarList()
        startPollTimer()
        onChange?()
    }

    // MARK: - Public fetch surface (called by aggregator)

    /// Returns events from start-of-today to `now + horizon` across all
    /// enabled calendars. Includes already-finished meetings from earlier
    /// today; the aggregator splits past vs upcoming. Empty on sign-out or error.
    func fetchTodayAndAhead(horizon: TimeInterval = 24 * 3600) async -> [MeetingEvent] {
        guard case .signedIn = state else { return [] }

        let calendars = enabledCalendars()
        guard !calendars.isEmpty else { return [] }

        guard let token = try? await msal.acquireTokenSilently() else { return [] }

        let now = Date()
        let end = now.addingTimeInterval(horizon)
        // Graph's calendarView only returns events whose START is inside the
        // [startDateTime, endDateTime] window. Anchor the lower bound at
        // start-of-today so we capture both still-running sessions AND any
        // already-finished morning meetings the popover wants to show.
        let queryStart = Calendar.current.startOfDay(for: now)
        let startStr = Self.iso8601UTC.string(from: queryStart)
        let endStr = Self.iso8601UTC.string(from: end)

        var all: [MeetingEvent] = []
        await withTaskGroup(of: [MeetingEvent].self) { group in
            var iterator = calendars.makeIterator()
            let initialBatch = min(Self.maxConcurrentCalendarRequests, calendars.count)

            for _ in 0..<initialBatch {
                guard !Task.isCancelled, let cal = iterator.next() else { break }
                let requestToken = msal.currentAccessToken ?? token
                group.addTask { @MainActor in
                    await self.fetchCalendarEvents(
                        cal,
                        initialToken: requestToken,
                        startStr: startStr,
                        endStr: endStr
                    )
                }
            }

            while let events = await group.next() {
                all.append(contentsOf: events)

                if !Task.isCancelled, let nextCal = iterator.next() {
                    let requestToken = msal.currentAccessToken ?? token
                    group.addTask { @MainActor in
                        await self.fetchCalendarEvents(
                            nextCal,
                            initialToken: requestToken,
                            startStr: startStr,
                            endStr: endStr
                        )
                    }
                }
            }
        }

        if Task.isCancelled {
            return []
        }

        return all.sorted { lhs, rhs in
            if lhs.startDate != rhs.startDate {
                return lhs.startDate < rhs.startDate
            }
            return lhs.id < rhs.id
        }
    }

    private func fetchCalendarEvents(
        _ cal: GraphTypes.Calendar,
        initialToken: String,
        startStr: String,
        endStr: String
    ) async -> [MeetingEvent] {
        guard let url = Self.calendarViewURL(calendarID: cal.id, start: startStr, end: endStr) else {
            return []
        }
        if Task.isCancelled {
            return []
        }
        do {
            var req = authedRequest(url: url, token: initialToken)
            var (data, response) = try await urlSession.data(for: req)
            var http = response as? HTTPURLResponse

            if http?.statusCode == 401 {
                let refreshedToken = try await msal.acquireTokenSilently(
                    forceRefresh: true,
                    failedToken: initialToken
                )
                req = authedRequest(url: url, token: refreshedToken)
                (data, response) = try await urlSession.data(for: req)
                http = response as? HTTPURLResponse
            }

            guard let http, http.statusCode == 200 else {
                return []
            }

            let decoded = try await Self.decodeOffMainActor(GraphTypes.EventListResponse.self, from: data)
            return decoded.value
                .filter { $0.isCancelled != true && $0.isAllDay != true }
                .compactMap { event in toMeetingEvent(event, calendar: cal) }
        } catch {
            // Skip this calendar on error — don't fail the whole sync.
            return []
        }
    }

    // MARK: - Internals

    private func refreshCalendarList() async {
        guard let token = try? await msal.acquireTokenSilently() else { return }
        guard let url = Self.calendarListURL() else { return }
        let req = authedRequest(url: url, token: token)
        do {
            let (data, _) = try await urlSession.data(for: req)
            let response = try await Self.decodeOffMainActor(GraphTypes.CalendarListResponse.self, from: data)
            availableCalendars = response.value
        } catch {
            // Surface but don't blow up the sign-in flow.
            state = .error("Couldn't load calendars: \(error.localizedDescription)")
        }
    }

    private func enabledCalendars() -> [GraphTypes.Calendar] {
        enabledCalendarIDs.isEmpty
            ? availableCalendars
            : availableCalendars.filter { enabledCalendarIDs.contains($0.id) }
    }

    static let calendarListSelect = "id,name,hexColor,isDefaultCalendar"

    static func calendarListURL() -> URL? {
        var components = URLComponents(url: Self.graphBase.appendingPathComponent("me/calendars"),
                                       resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "$select", value: calendarListSelect),
        ]
        return components?.url
    }

    static func calendarViewURL(calendarID: String, start: String, end: String) -> URL? {
        var components = URLComponents(url: Self.graphBase.appendingPathComponent("me/calendars/\(calendarID)/calendarView"),
                                       resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "startDateTime", value: start),
            URLQueryItem(name: "endDateTime", value: end),
            URLQueryItem(name: "$top", value: "100"),
            URLQueryItem(name: "$select", value: "id,iCalUId,subject,start,end,location,bodyPreview,onlineMeeting,webLink,isAllDay,isCancelled,attendees,responseStatus"),
            URLQueryItem(name: "$orderby", value: "start/dateTime"),
        ]
        return components?.url
    }

    nonisolated static func decodeOffMainActor<T: Decodable & Sendable>(
        _ type: T.Type,
        from data: Data
    ) async throws -> T {
        try await Task.detached(priority: .utility) {
            try JSONDecoder().decode(type, from: data)
        }.value
    }

    private func authedRequest(url: URL, token: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        // Force UTC for all dateTime fields — simplifies our decode path.
        req.setValue("outlook.timezone=\"UTC\"", forHTTPHeaderField: "Prefer")
        return req
    }

    private func toMeetingEvent(_ event: GraphTypes.Event, calendar: GraphTypes.Calendar) -> MeetingEvent? {
        guard let start = parseGraphDate(event.start.dateTime),
              let end = parseGraphDate(event.end.dateTime) else {
            return nil
        }

        var details: [String] = []
        if let preview = event.bodyPreview, !preview.isEmpty { details.append(preview) }
        if let join = event.onlineMeeting?.joinUrl, !join.isEmpty { details.append(join) }
        if let web = event.webLink, !web.isEmpty { details.append(web) }
        if let loc = event.location?.displayName, !loc.isEmpty { details.append(loc) }

        let attendees: [String] = (event.attendees ?? []).compactMap { attendee in
            if let name = attendee.emailAddress.name, !name.isEmpty { return name }
            return attendee.emailAddress.address
        }

        return MeetingEvent(
            id: "graph:\(event.id)",
            title: event.subject ?? "(Untitled)",
            startDate: start,
            endDate: end,
            location: event.location?.displayName,
            rawDetails: details.joined(separator: "\n"),
            calendarTitle: calendar.name,
            calendarColor: parseHex(calendar.hexColor),
            source: .graph,
            attendees: attendees,
            rsvp: Self.rsvp(from: event.responseStatus?.response),
            iCalUID: event.iCalUId,
            calendarWebURL: event.webLink.flatMap(URL.init(string:))
        )
    }

    /// Maps a Graph `responseStatus.response` string onto our RSVP enum.
    /// Organizer and unknown/missing values map to `.unknown` (always fires).
    private static func rsvp(from response: String?) -> MeetingEvent.RSVP {
        switch response {
        case "accepted":           return .accepted
        case "tentativelyAccepted": return .tentative
        case "declined":           return .declined
        case "notResponded":       return .needsAction
        default:                   return .unknown // none / organizer / nil
        }
    }

    private func parseGraphDate(_ raw: String) -> Date? {
        // Graph returns "2026-04-30T13:00:00.0000000" (no Z) when Prefer header
        // forces UTC. ISO8601DateFormatter doesn't accept 7-digit fractional
        // seconds, so we use a DateFormatter with explicit format.
        let trimmed = String(raw.prefix(19)) // "yyyy-MM-ddTHH:mm:ss"
        return Self.fixedFormatter.date(from: trimmed)
    }

    private func parseHex(_ hex: String?) -> MeetingEvent.ColorRGBA? {
        guard var hex = hex else { return nil }
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        return MeetingEvent.ColorRGBA(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255,
            alpha: 1.0
        )
    }

    /// NOT `Timer.scheduledTimer`: that enrolls the timer in `.default` runloop
    /// mode only, so it stalls while a menu or the popover is tracking, and it
    /// is App Nap-vulnerable in a menu bar app. Every other timer in the app
    /// already uses the `Timer(...)` + `.common` form; this one was the last
    /// holdout. It matters most for a Microsoft 365-only user: EventKit's
    /// 30-second poll never starts for them (it is gated on calendar
    /// permission), so this timer is the only thing pulling in changed events.
    private func startPollTimer() {
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: 2 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.onChange?()
            }
        }
        pollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    // MARK: - Static formatters

    /// "2026-04-30T13:00:00Z" — what Graph expects for query params.
    private static let iso8601UTC: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    /// Parses Graph's "2026-04-30T13:00:00" (no fractional, no zone, in UTC because
    /// of the Prefer header).
    private static let fixedFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()
}
