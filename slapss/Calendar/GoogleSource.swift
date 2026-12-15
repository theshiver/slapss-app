import Combine
import Foundation

@MainActor
final class GoogleSource: ObservableObject {
    enum SignInState: Equatable {
        case signedOut
        case signingIn
        case signedIn(displayName: String?)
        case error(String)
    }

    @Published private(set) var state: SignInState = .signedOut
    @Published private(set) var availableCalendars: [GoogleTypes.CalendarListEntry] = []

    var enabledCalendarIDs: Set<String> = []
    var onChange: (() -> Void)?

    private let client: GoogleOAuthClient
    private let urlSession: URLSession
    private var pollTimer: Timer?
    private var lastFetchedEvents: [MeetingEvent] = []

    private static let maxConcurrentCalendarRequests = 4

    private enum CalendarFetchResult {
        case events([MeetingEvent])
        case fallback(calendarID: String)
        case fatalAuthError(String)
        case cancelled
    }

    init() {
        self.client = GoogleOAuthClient()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.waitsForConnectivity = false
        self.urlSession = URLSession(configuration: config)

        if client.isConfigured && client.isSignedIn {
            Task { await self.completeSignIn() }
        }
    }

    deinit {
        pollTimer?.invalidate()
    }

    var isConfigured: Bool { client.isConfigured }
    var signedInEmail: String? { client.account?.email }

    func signIn() async {
        guard client.isConfigured else {
            state = .error("Google sign-in isn't configured.")
            return
        }
        state = .signingIn
        do {
            try await client.signIn()
            await completeSignIn()
        } catch {
            let typed = GoogleOAuthClient.classify(error)
            state = .error(typed.localizedDescription)
        }
    }

    func signOut() async {
        await client.signOut()
        state = .signedOut
        availableCalendars = []
        lastFetchedEvents = []
        pollTimer?.invalidate()
        pollTimer = nil
        onChange?()
    }

    func completeSignIn() async {
        state = .signedIn(displayName: client.account?.email)
        await refreshCalendarList()
        startPollTimer()
        onChange?()
    }

    func refreshCalendarList() async {
        let token: String
        do {
            token = try await client.acquireTokenSilently()
        } catch let error as GoogleOAuthClient.SignInError {
            switch error {
            case .noRefreshToken, .refreshTokenRevoked:
                state = .error(error.localizedDescription)
                lastFetchedEvents = []
            default:
                state = .error("Couldn't load calendars: \(error.localizedDescription)")
            }
            return
        } catch {
            state = .error("Couldn't load calendars: \(error.localizedDescription)")
            return
        }

        guard let url = Self.calendarListURL() else { return }

        do {
            var req = authedRequest(url: url, token: token)
            var (data, response) = try await urlSession.data(for: req)
            var http = response as? HTTPURLResponse

            if http?.statusCode == 401 {
                let refreshedToken = try await client.acquireTokenSilently(
                    forceRefresh: true,
                    failedToken: token
                )
                req = authedRequest(url: url, token: refreshedToken)
                (data, response) = try await urlSession.data(for: req)
                http = response as? HTTPURLResponse
            }

            guard let http else {
                state = .error("Couldn't load calendars: bad server response.")
                return
            }
            if http.statusCode == 401 {
                state = .error("Google session expired. Please sign in again.")
                lastFetchedEvents = []
                return
            }
            guard http.statusCode == 200 else {
                state = .error("Couldn't load calendars (HTTP \(http.statusCode)).")
                return
            }

            let decoded = try await Self.decodeOffMainActor(GoogleTypes.CalendarListResponse.self, from: data)
            availableCalendars = (decoded.items ?? []).sorted { lhs, rhs in
                let lhsPrimary = lhs.primary == true
                let rhsPrimary = rhs.primary == true
                if lhsPrimary != rhsPrimary { return lhsPrimary }
                let lhsName = lhs.summaryOverride ?? lhs.summary ?? lhs.id
                let rhsName = rhs.summaryOverride ?? rhs.summary ?? rhs.id
                return lhsName.localizedCaseInsensitiveCompare(rhsName) == .orderedAscending
            }
            if case .error = state {
                state = .signedIn(displayName: client.account?.email)
            }
        } catch let error as GoogleOAuthClient.SignInError {
            switch error {
            case .noRefreshToken, .refreshTokenRevoked:
                state = .error(error.localizedDescription)
                lastFetchedEvents = []
            default:
                state = .error("Couldn't load calendars: \(error.localizedDescription)")
            }
        } catch {
            state = .error("Couldn't load calendars: \(error.localizedDescription)")
        }
    }

    func fetchTodayAndAhead(horizon: TimeInterval = 24 * 3600) async -> [MeetingEvent] {
        guard case .signedIn = state else { return [] }

        let calendars = enabledCalendars()
        guard !calendars.isEmpty else {
            lastFetchedEvents = []
            return []
        }

        let token: String
        do {
            token = try await client.acquireTokenSilently()
        } catch let error as GoogleOAuthClient.SignInError {
            switch error {
            case .noRefreshToken, .refreshTokenRevoked:
                state = .error(error.localizedDescription)
                lastFetchedEvents = []
                return []
            default:
                return lastFetchedEvents
            }
        } catch {
            return lastFetchedEvents
        }

        let now = Date()
        let end = now.addingTimeInterval(horizon)
        let queryStart = Calendar.current.startOfDay(for: now)
        let startStr = Self.iso8601UTC.string(from: queryStart)
        let endStr = Self.iso8601UTC.string(from: end)

        let cachedByCalendarID = Dictionary(grouping: lastFetchedEvents, by: \.calendarID)
        var all: [MeetingEvent] = []
        var fatalErrorMessage: String?

        await withTaskGroup(of: CalendarFetchResult.self) { group in
            var iterator = calendars.makeIterator()
            let initialBatch = min(Self.maxConcurrentCalendarRequests, calendars.count)

            for _ in 0..<initialBatch {
                guard !Task.isCancelled, let cal = iterator.next() else { break }
                let requestToken = client.currentAccessToken ?? token
                group.addTask { @MainActor in
                    await self.fetchCalendarEvents(
                        cal,
                        initialToken: requestToken,
                        startStr: startStr,
                        endStr: endStr
                    )
                }
            }

            while let result = await group.next() {
                switch result {
                case .events(let events):
                    all.append(contentsOf: events)
                case .fallback(let calendarID):
                    all.append(contentsOf: cachedByCalendarID[calendarID] ?? [])
                case .fatalAuthError(let message):
                    if fatalErrorMessage == nil {
                        fatalErrorMessage = message
                    }
                    group.cancelAll()
                case .cancelled:
                    break
                }

                if fatalErrorMessage == nil, !Task.isCancelled, let nextCal = iterator.next() {
                    let requestToken = client.currentAccessToken ?? token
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

        if let fatalErrorMessage {
            if case .signedIn = state {
                state = .error(fatalErrorMessage)
            }
            lastFetchedEvents = []
            return []
        }

        if Task.isCancelled {
            return []
        }

        let sorted = all.sorted { lhs, rhs in
            if lhs.startDate != rhs.startDate {
                return lhs.startDate < rhs.startDate
            }
            return lhs.id < rhs.id
        }
        lastFetchedEvents = sorted
        return sorted
    }

    private func fetchCalendarEvents(
        _ cal: GoogleTypes.CalendarListEntry,
        initialToken: String,
        startStr: String,
        endStr: String
    ) async -> CalendarFetchResult {
        guard let url = Self.eventsURL(calendarID: cal.id, timeMin: startStr, timeMax: endStr) else {
            return .events([])
        }
        if Task.isCancelled {
            return .cancelled
        }
        do {
            var req = authedRequest(url: url, token: initialToken)
            var (data, response) = try await urlSession.data(for: req)
            var http = response as? HTTPURLResponse

            if http?.statusCode == 401 {
                let refreshedToken = try await client.acquireTokenSilently(
                    forceRefresh: true,
                    failedToken: initialToken
                )
                req = authedRequest(url: url, token: refreshedToken)
                (data, response) = try await urlSession.data(for: req)
                http = response as? HTTPURLResponse
            }

            if http?.statusCode == 401 {
                return .fatalAuthError("Google access expired or was revoked. Please sign in again.")
            }

            guard let http, http.statusCode == 200 else {
                return .fallback(calendarID: cal.id)
            }

            let decoded = try await Self.decodeOffMainActor(GoogleTypes.EventListResponse.self, from: data)
            let events = (decoded.items ?? [])
                .filter { $0.status != "cancelled" && $0.start?.dateTime != nil && $0.end?.dateTime != nil }
                .compactMap { toMeetingEvent($0, calendar: cal) }
            return .events(events)
        } catch is CancellationError {
            return .cancelled
        } catch let error as URLError where error.code == .cancelled {
            return .cancelled
        } catch let error as GoogleOAuthClient.SignInError {
            switch error {
            case .noRefreshToken, .refreshTokenRevoked:
                return .fatalAuthError(error.localizedDescription)
            default:
                return .fallback(calendarID: cal.id)
            }
        } catch {
            return .fallback(calendarID: cal.id)
        }
    }

    private func enabledCalendars() -> [GoogleTypes.CalendarListEntry] {
        enabledCalendarIDs.isEmpty
            ? availableCalendars
            : availableCalendars.filter { enabledCalendarIDs.contains($0.id) }
    }

    static let calendarListFields = "items(id,summary,summaryOverride,backgroundColor,primary)"
    static let eventsFields = "items(id,iCalUID,status,summary,description,location,htmlLink,hangoutLink,conferenceData(entryPoints(entryPointType,uri)),start(dateTime),end(dateTime),attendees(email,displayName,responseStatus,self))"

    static func calendarListURL() -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.googleapis.com"
        components.path = "/calendar/v3/users/me/calendarList"
        components.queryItems = [
            URLQueryItem(name: "fields", value: calendarListFields),
        ]
        return components.url
    }

    static func eventsURL(calendarID: String, timeMin: String, timeMax: String) -> URL? {
        // Google calendar IDs often include #, +, / or @ and must encode as a single path segment.
        let unreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let encodedID = calendarID.addingPercentEncoding(withAllowedCharacters: unreserved) else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.googleapis.com"
        components.percentEncodedPath = "/calendar/v3/calendars/\(encodedID)/events"
        components.queryItems = [
            URLQueryItem(name: "timeMin", value: timeMin),
            URLQueryItem(name: "timeMax", value: timeMax),
            URLQueryItem(name: "singleEvents", value: "true"),
            URLQueryItem(name: "orderBy", value: "startTime"),
            URLQueryItem(name: "showDeleted", value: "false"),
            URLQueryItem(name: "maxResults", value: "100"),
            URLQueryItem(name: "fields", value: eventsFields),
        ]
        return components.url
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
        return req
    }

    private func toMeetingEvent(_ event: GoogleTypes.Event, calendar: GoogleTypes.CalendarListEntry) -> MeetingEvent? {
        guard let startRaw = event.start?.dateTime,
              let endRaw = event.end?.dateTime,
              let start = Self.parseGoogleDate(startRaw),
              let end = Self.parseGoogleDate(endRaw) else {
            return nil
        }

        var details: [String] = []
        if let hangout = event.hangoutLink, !hangout.isEmpty {
            details.append(hangout)
        }
        if let entryPoints = event.conferenceData?.entryPoints {
            for entryPoint in entryPoints where entryPoint.entryPointType == "video" {
                if let uri = entryPoint.uri, !uri.isEmpty {
                    details.append(uri)
                }
            }
        }
        if let description = event.description, !description.isEmpty {
            details.append(description)
        }
        if let location = event.location, !location.isEmpty {
            details.append(location)
        }

        let attendees: [String] = (event.attendees ?? []).compactMap { attendee in
            if let name = attendee.displayName, !name.isEmpty { return name }
            if let email = attendee.email, !email.isEmpty { return email }
            return nil
        }

        let selfAttendee = event.attendees?.first(where: { $0.isSelf == true })

        return MeetingEvent(
            id: "google:\(calendar.id):\(event.id)",
            title: event.summary ?? "(Untitled)",
            startDate: start,
            endDate: end,
            location: event.location,
            rawDetails: details.joined(separator: "\n"),
            calendarTitle: calendar.summaryOverride ?? calendar.summary ?? calendar.id,
            calendarColor: parseHex(calendar.backgroundColor),
            calendarID: calendar.id,
            source: .google,
            attendees: attendees,
            rsvp: Self.rsvp(from: selfAttendee?.responseStatus),
            iCalUID: event.iCalUID,
            calendarWebURL: event.htmlLink.flatMap(URL.init(string:)),
            googleAuthUserEmail: client.account?.email
        )
    }

    private static func rsvp(from response: String?) -> MeetingEvent.RSVP {
        switch response {
        case "accepted":    return .accepted
        case "tentative":   return .tentative
        case "declined":    return .declined
        case "needsAction": return .needsAction
        default:            return .unknown
        }
    }

    private static func parseGoogleDate(_ raw: String) -> Date? {
        rfc3339Fractional.date(from: raw) ?? rfc3339.date(from: raw)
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

    // NOT Timer.scheduledTimer: .default runloop mode stalls while menus/popovers
    // track and is App Nap-vulnerable in a menu bar app.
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

    private static let iso8601UTC: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    private static let rfc3339Fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let rfc3339: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
}
