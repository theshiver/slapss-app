import Foundation

nonisolated enum GoogleTypes {
    nonisolated struct CalendarListResponse: Decodable, Sendable {
        let items: [CalendarListEntry]?
    }

    nonisolated struct CalendarListEntry: Decodable, Identifiable, Sendable {
        let id: String
        let summary: String?
        let summaryOverride: String?
        let backgroundColor: String?
        let primary: Bool?
        let selected: Bool?
        let accessRole: String?
    }

    nonisolated struct EventListResponse: Decodable, Sendable {
        let items: [Event]?
    }

    nonisolated struct Event: Decodable, Sendable {
        let id: String
        let iCalUID: String?
        let status: String?
        let summary: String?
        let description: String?
        let location: String?
        let htmlLink: String?
        let hangoutLink: String?
        let conferenceData: ConferenceData?
        let start: EventDateTime?
        let end: EventDateTime?
        let attendees: [Attendee]?
    }

    nonisolated struct EventDateTime: Decodable, Sendable {
        let dateTime: String?
        let date: String?
        let timeZone: String?
    }

    nonisolated struct ConferenceData: Decodable, Sendable {
        let entryPoints: [EntryPoint]?
    }

    nonisolated struct EntryPoint: Decodable, Sendable {
        let entryPointType: String?
        let uri: String?
    }

    nonisolated struct Attendee: Decodable, Sendable {
        let email: String?
        let displayName: String?
        let responseStatus: String?
        let isSelf: Bool?

        nonisolated enum CodingKeys: String, CodingKey {
            case email
            case displayName
            case responseStatus
            case isSelf = "self"
        }
    }
}
