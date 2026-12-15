import Foundation
import XCTest
@testable import slapss

final class CalendarProjectionAndDecodeTests: XCTestCase {
    func testGoogleCalendarListURLIncludesFieldsProjection() throws {
        let url = try XCTUnwrap(GoogleSource.calendarListURL())
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))

        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "www.googleapis.com")
        XCTAssertEqual(components.path, "/calendar/v3/users/me/calendarList")

        let query = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(
            query["fields"],
            "items(id,summary,summaryOverride,backgroundColor,primary)"
        )
    }

    func testGoogleEventsURLIncludesFieldsProjectionAndEncodesCalendarID() throws {
        let url = try XCTUnwrap(
            GoogleSource.eventsURL(
                calendarID: "team+eng@group.calendar.google.com",
                timeMin: "2026-12-14T00:00:00Z",
                timeMax: "2026-12-15T00:00:00Z"
            )
        )
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))

        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "www.googleapis.com")
        XCTAssertEqual(
            components.percentEncodedPath,
            "/calendar/v3/calendars/team%2Beng%40group.calendar.google.com/events"
        )

        let query = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(query["timeMin"], "2026-12-14T00:00:00Z")
        XCTAssertEqual(query["timeMax"], "2026-12-15T00:00:00Z")
        XCTAssertEqual(query["singleEvents"], "true")
        XCTAssertEqual(query["orderBy"], "startTime")
        XCTAssertEqual(query["showDeleted"], "false")
        XCTAssertEqual(query["maxResults"], "100")
        XCTAssertEqual(
            query["fields"],
            "items(id,iCalUID,status,summary,description,location,htmlLink,hangoutLink,conferenceData(entryPoints(entryPointType,uri)),start(dateTime),end(dateTime),attendees(email,displayName,responseStatus,self))"
        )
    }

    func testGraphCalendarListURLIncludesSelectProjection() throws {
        let url = try XCTUnwrap(GraphSource.calendarListURL())
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))

        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "graph.microsoft.com")
        XCTAssertEqual(components.path, "/v1.0/me/calendars")

        let query = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(query["$select"], "id,name,hexColor,isDefaultCalendar")
    }

    func testGraphCalendarViewURLIncludesSelectProjection() throws {
        let url = try XCTUnwrap(
            GraphSource.calendarViewURL(
                calendarID: "cal-primary",
                start: "2026-12-14T00:00:00Z",
                end: "2026-12-15T00:00:00Z"
            )
        )
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))

        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "graph.microsoft.com")
        XCTAssertEqual(components.path, "/v1.0/me/calendars/cal-primary/calendarView")

        let query = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(
            query["$select"],
            "id,iCalUId,subject,start,end,location,bodyPreview,onlineMeeting,webLink,isAllDay,isCancelled,attendees,responseStatus"
        )
    }

    func testDecodeProjectedGoogleCalendarListOffMainActor() async throws {
        let json = """
        {
          "items": [
            {
              "id": "primary@example.com",
              "summary": "Work",
              "summaryOverride": "Main Work",
              "backgroundColor": "#4285F4",
              "primary": true
            }
          ]
        }
        """
        let data = Data(json.utf8)

        let decoded = try await GoogleSource.decodeOffMainActor(
            GoogleTypes.CalendarListResponse.self,
            from: data
        )

        let items = try XCTUnwrap(decoded.items)
        XCTAssertEqual(items.count, 1)
        let entry = items[0]
        XCTAssertEqual(entry.id, "primary@example.com")
        XCTAssertEqual(entry.summary, "Work")
        XCTAssertEqual(entry.summaryOverride, "Main Work")
        XCTAssertEqual(entry.backgroundColor, "#4285F4")
        XCTAssertEqual(entry.primary, true)
        XCTAssertNil(entry.selected)
        XCTAssertNil(entry.accessRole)
    }

    func testDecodeProjectedGoogleEventsOffMainActor() async throws {
        let json = """
        {
          "items": [
            {
              "id": "evt-1",
              "iCalUID": "ical-1@google.com",
              "status": "confirmed",
              "summary": "Design Review",
              "description": "Walk through Q1 roadmap",
              "location": "Room 4B",
              "htmlLink": "https://calendar.google.com/event?eid=1",
              "hangoutLink": "https://meet.google.com/abc-defg-hij",
              "conferenceData": {
                "entryPoints": [
                  {
                    "entryPointType": "video",
                    "uri": "https://meet.google.com/abc-defg-hij"
                  }
                ]
              },
              "start": { "dateTime": "2026-12-14T18:00:00Z" },
              "end": { "dateTime": "2026-12-14T18:30:00Z" },
              "attendees": [
                {
                  "email": "me@example.com",
                  "displayName": "Me",
                  "responseStatus": "accepted",
                  "self": true
                },
                {
                  "email": "peer@example.com",
                  "displayName": "Peer",
                  "responseStatus": "tentative"
                }
              ]
            },
            {
              "id": "evt-allday",
              "status": "confirmed",
              "summary": "Company Holiday",
              "start": {},
              "end": {}
            }
          ]
        }
        """
        let data = Data(json.utf8)

        let decoded = try await GoogleSource.decodeOffMainActor(
            GoogleTypes.EventListResponse.self,
            from: data
        )

        let items = try XCTUnwrap(decoded.items)
        XCTAssertEqual(items.count, 2)

        let timed = items[0]
        XCTAssertEqual(timed.id, "evt-1")
        XCTAssertEqual(timed.iCalUID, "ical-1@google.com")
        XCTAssertEqual(timed.status, "confirmed")
        XCTAssertEqual(timed.summary, "Design Review")
        XCTAssertEqual(timed.description, "Walk through Q1 roadmap")
        XCTAssertEqual(timed.location, "Room 4B")
        XCTAssertEqual(timed.htmlLink, "https://calendar.google.com/event?eid=1")
        XCTAssertEqual(timed.hangoutLink, "https://meet.google.com/abc-defg-hij")
        XCTAssertEqual(timed.conferenceData?.entryPoints?.first?.entryPointType, "video")
        XCTAssertEqual(timed.conferenceData?.entryPoints?.first?.uri, "https://meet.google.com/abc-defg-hij")
        XCTAssertEqual(timed.start?.dateTime, "2026-12-14T18:00:00Z")
        XCTAssertNil(timed.start?.date)
        XCTAssertNil(timed.start?.timeZone)
        XCTAssertEqual(timed.end?.dateTime, "2026-12-14T18:30:00Z")
        XCTAssertEqual(timed.attendees?.count, 2)
        XCTAssertEqual(timed.attendees?[0].email, "me@example.com")
        XCTAssertEqual(timed.attendees?[0].displayName, "Me")
        XCTAssertEqual(timed.attendees?[0].responseStatus, "accepted")
        XCTAssertEqual(timed.attendees?[0].isSelf, true)
        XCTAssertNil(timed.attendees?[1].isSelf)

        let allDay = items[1]
        XCTAssertEqual(allDay.id, "evt-allday")
        XCTAssertNil(allDay.start?.dateTime)
        XCTAssertNil(allDay.end?.dateTime)
    }

    func testDecodeProjectedGraphCalendarListOffMainActor() async throws {
        let json = """
        {
          "value": [
            {
              "id": "AAMkAGI2",
              "name": "Calendar",
              "hexColor": "#0078D4",
              "isDefaultCalendar": true
            }
          ]
        }
        """
        let data = Data(json.utf8)

        let decoded = try await GraphSource.decodeOffMainActor(
            GraphTypes.CalendarListResponse.self,
            from: data
        )

        XCTAssertEqual(decoded.value.count, 1)
        let cal = decoded.value[0]
        XCTAssertEqual(cal.id, "AAMkAGI2")
        XCTAssertEqual(cal.name, "Calendar")
        XCTAssertEqual(cal.hexColor, "#0078D4")
        XCTAssertEqual(cal.isDefaultCalendar, true)
    }

    func testDecodeProjectedGraphEventsOffMainActor() async throws {
        let json = """
        {
          "value": [
            {
              "id": "graph-evt-1",
              "iCalUId": "040000008200E000",
              "subject": "Weekly Sync",
              "start": { "dateTime": "2026-12-14T19:00:00.0000000", "timeZone": "UTC" },
              "end": { "dateTime": "2026-12-14T19:30:00.0000000", "timeZone": "UTC" },
              "location": { "displayName": "Teams" },
              "bodyPreview": "Agenda attached",
              "onlineMeeting": { "joinUrl": "https://teams.microsoft.com/l/meetup-join/123" },
              "webLink": "https://outlook.office365.com/owa/?itemid=1",
              "isAllDay": false,
              "isCancelled": false,
              "attendees": [
                {
                  "emailAddress": {
                    "name": "Alex",
                    "address": "alex@contoso.com"
                  }
                }
              ],
              "responseStatus": { "response": "accepted" }
            }
          ]
        }
        """
        let data = Data(json.utf8)

        let decoded = try await GraphSource.decodeOffMainActor(
            GraphTypes.EventListResponse.self,
            from: data
        )

        XCTAssertEqual(decoded.value.count, 1)
        let event = decoded.value[0]
        XCTAssertEqual(event.id, "graph-evt-1")
        XCTAssertEqual(event.iCalUId, "040000008200E000")
        XCTAssertEqual(event.subject, "Weekly Sync")
        XCTAssertEqual(event.start.dateTime, "2026-12-14T19:00:00.0000000")
        XCTAssertEqual(event.start.timeZone, "UTC")
        XCTAssertEqual(event.end.dateTime, "2026-12-14T19:30:00.0000000")
        XCTAssertEqual(event.location?.displayName, "Teams")
        XCTAssertEqual(event.bodyPreview, "Agenda attached")
        XCTAssertEqual(event.onlineMeeting?.joinUrl, "https://teams.microsoft.com/l/meetup-join/123")
        XCTAssertEqual(event.webLink, "https://outlook.office365.com/owa/?itemid=1")
        XCTAssertEqual(event.isAllDay, false)
        XCTAssertEqual(event.isCancelled, false)
        XCTAssertEqual(event.attendees?.first?.emailAddress.name, "Alex")
        XCTAssertEqual(event.attendees?.first?.emailAddress.address, "alex@contoso.com")
        XCTAssertEqual(event.responseStatus?.response, "accepted")
    }
}
