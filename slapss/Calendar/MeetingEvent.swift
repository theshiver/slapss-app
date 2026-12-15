//
//  MeetingEvent.swift
//  slapss
//
//  Unified meeting model. Sources (EventKit, Graph) project their native
//  events onto this type so the rest of the app works in one currency.
//

import Foundation

struct MeetingEvent: Identifiable, Hashable {
    /// Stable identity across refreshes. EventKit uses `eventIdentifier`,
    /// Graph uses the event's `id`, reminders use the EKReminder identifier.
    /// Prefix with the source/kind so collisions across sources are impossible.
    let id: String
    let title: String
    let startDate: Date
    let endDate: Date
    let location: String?
    /// Raw text fields the link detector may scan (notes/body, location, URL).
    let rawDetails: String
    let calendarTitle: String
    let calendarColor: ColorRGBA?
    /// Stable identifier of the originating calendar. Set for EventKit calendar
    /// events (`EKCalendar.calendarIdentifier`); nil for reminders and Graph
    /// events. Used to look up per-calendar preferences such as the Google
    /// `authuser` index. Defaults to nil so existing call sites stay valid.
    var calendarID: String? = nil
    let source: Source
    let attendees: [String]
    var kind: Kind = .meeting
    var rsvp: RSVP = .unknown
    var iCalUID: String? = nil
    var calendarWebURL: URL? = nil
    var matchedEventKitIdentifier: String? = nil
    var googleAuthUserEmail: String? = nil
    /// First detected meeting URL (Zoom / Teams / Meet / Webex / etc.),
    /// precomputed once at initialization so repeated UI reads are O(1).
    let joinURL: URL?

    enum Source: String, Hashable {
        case eventKit
        case graph
        case google
    }

    /// Current user's response to a meeting invite. Only `.tentative` and
    /// `.declined` are treated as "not accepted" by the overlay filter;
    /// everything else (including `.needsAction` and `.unknown`) still fires.
    enum RSVP: String, Hashable {
        case accepted
        case tentative
        case declined
        /// Invited but not yet responded (Graph `notResponded`, EK `.pending`).
        case needsAction
        /// No RSVP info: organizer, personal/local event, or source didn't set it.
        case unknown
    }

    enum Kind: String, Hashable {
        /// A scheduled calendar event with a start and end time.
        case meeting
        /// An EKReminder rendered as an instant-in-time entry. `startDate`
        /// equals `endDate` (both = due date). Treated read-only by the
        /// scheduler — never fires the full-screen overlay.
        case reminder
    }

    /// Lightweight color carrier so the model stays free of AppKit/SwiftUI imports.
    struct ColorRGBA: Hashable {
        let red: Double
        let green: Double
        let blue: Double
        let alpha: Double
    }

    init(
        id: String,
        title: String,
        startDate: Date,
        endDate: Date,
        location: String?,
        rawDetails: String,
        calendarTitle: String,
        calendarColor: ColorRGBA?,
        calendarID: String? = nil,
        source: Source,
        attendees: [String],
        kind: Kind = .meeting,
        rsvp: RSVP = .unknown,
        iCalUID: String? = nil,
        calendarWebURL: URL? = nil,
        matchedEventKitIdentifier: String? = nil,
        googleAuthUserEmail: String? = nil
    ) {
        self.id = id
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.location = location
        self.rawDetails = rawDetails
        self.calendarTitle = calendarTitle
        self.calendarColor = calendarColor
        self.calendarID = calendarID
        self.source = source
        self.attendees = attendees
        self.kind = kind
        self.rsvp = rsvp
        self.iCalUID = iCalUID
        self.calendarWebURL = calendarWebURL
        self.matchedEventKitIdentifier = matchedEventKitIdentifier
        self.googleAuthUserEmail = googleAuthUserEmail
        if let fromDetails = MeetingLinkDetector.firstURL(in: rawDetails) {
            self.joinURL = fromDetails
        } else if let location, !location.isEmpty, !rawDetails.contains(location) {
            self.joinURL = MeetingLinkDetector.firstURL(in: location)
        } else {
            self.joinURL = nil
        }
    }

    /// Convenience predicate; reminders branch differently in scheduling and
    /// rendering paths.
    var isReminder: Bool { kind == .reminder }

    /// Raw EventKit `eventIdentifier`, extracted from `id` for calendar
    /// events only (not reminders, not Graph events). `EventKitSource`
    /// prefixes event IDs with `"ek:"` and reminder IDs with `"reminder:"` —
    /// stripping the known prefix is simpler than threading a second stored
    /// property through every source and call site for one feature.
    /// Returns nil for anything that doesn't have a native Calendar.app
    /// entry to open (reminders, Microsoft Graph events).
    /// The id also carries an `"#<occurrence-timestamp>"` suffix so recurring
    /// occurrences stay distinct (see `EventKitSource.toMeetingEvent`). Calendar.app's
    /// URL scheme wants the bare event identifier, so strip it back off here.
    var eventKitIdentifier: String? {
        if let matchedEventKitIdentifier { return matchedEventKitIdentifier }
        guard source == .eventKit, !isReminder, id.hasPrefix("ek:") else { return nil }
        let body = String(id.dropFirst("ek:".count))
        guard let separator = body.lastIndex(of: "#") else { return body }
        return String(body[body.startIndex..<separator])
    }
}

// MARK: - Display helpers

extension MeetingEvent {
    /// "2:00 PM – 3:00 PM" or "14:00 – 15:00" — respects the user's
    /// 12/24-hour clock preference from System Settings.
    var timeRangeString: String {
        "\(Self.timeFormatter.string(from: startDate)) – \(Self.timeFormatter.string(from: endDate))"
    }

    /// "2:00 PM" or "14:00" — respects the user's 12/24-hour preference.
    var startTimeString: String {
        Self.timeFormatter.string(from: startDate)
    }

    /// Shared short-time formatter. `.short` style honours the locale's
    /// 12/24-hour preference (set in System Settings → General → Language
    /// & Region) without requiring a hard-coded format string.
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    /// "30m" / "1h 15m" — compact duration for list rows. Takes the active
    /// `LocalizationManager` so the hour/minute units follow the app's
    /// language switcher instead of being hardcoded English abbreviations
    /// (a gap noticed after v1.8's localization pass — everything else in
    /// the popover switched languages except this).
    func durationString(lm: LocalizationManager) -> String {
        let total = Int(endDate.timeIntervalSince(startDate) / 60)
        let hours = total / 60
        let minutes = total % 60
        if hours > 0 && minutes > 0 { return lm.t("duration.hoursMinutes", hours, minutes) }
        if hours > 0 { return lm.t("duration.hoursOnly", hours) }
        return lm.t("duration.minutesOnly", max(1, minutes))
    }

    /// "in 12 minutes" / "starting now" / "started 3 minutes ago"
    var relativeStartString: String {
        let interval = startDate.timeIntervalSinceNow
        let minutes = Int(interval / 60)

        if minutes > 1 {
            return "starts in \(minutes) minutes"
        } else if minutes == 1 {
            return "starts in 1 minute"
        } else if minutes == 0 {
            return "starting now"
        } else if minutes == -1 {
            return "started 1 minute ago"
        } else {
            return "started \(-minutes) minutes ago"
        }
    }
}
