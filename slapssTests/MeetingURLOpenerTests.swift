//
//  MeetingURLOpenerTests.swift
//  slapssTests
//

import Foundation
import XCTest
@testable import slapss

@MainActor
final class MeetingURLOpenerTests: XCTestCase {
    private func makeURL(
        _ string: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> URL {
        try XCTUnwrap(URL(string: string), "Expected valid URL: \(string)", file: file, line: line)
    }

    // MARK: - Google Meet authuser handling

    func testGoogleMeetAppendsAuthUserForExactHost() throws {
        let url = try makeURL("https://meet.google.com/abc-defg-hij")
        var openedURL: URL?

        MeetingURLOpener.open(
            url,
            authUser: "user@example.com",
            canOpenDeepLink: { _ in
                XCTFail("Google Meet URL should not check Teams deep-link handler")
                return false
            },
            openURL: { openedURL = $0 }
        )

        XCTAssertEqual(openedURL?.absoluteString, "https://meet.google.com/abc-defg-hij?authuser=user@example.com")
    }

    func testGoogleMeetAppendsAuthUserCaseInsensitively() throws {
        let url = try makeURL("HTTPS://MEET.GOOGLE.COM/abc-defg-hij")
        var openedURL: URL?

        MeetingURLOpener.open(
            url,
            authUser: "1",
            canOpenDeepLink: { _ in false },
            openURL: { openedURL = $0 }
        )

        let resolved = try XCTUnwrap(openedURL)
        let components = try XCTUnwrap(URLComponents(url: resolved, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host?.lowercased(), "meet.google.com")
        XCTAssertEqual(components.queryItems, [URLQueryItem(name: "authuser", value: "1")])
    }

    func testGoogleMeetReplacesExistingAuthUserAndPreservesOtherQueryItems() throws {
        let url = try makeURL("https://meet.google.com/abc-defg-hij?foo=bar&authuser=0")
        let result = MeetingURLOpener.applyAuthUserIfNeeded(url, provider: .googleMeet, authUser: "user@example.com")
        let components = try XCTUnwrap(URLComponents(url: result, resolvingAgainstBaseURL: false))

        XCTAssertEqual(
            components.queryItems,
            [
                URLQueryItem(name: "foo", value: "bar"),
                URLQueryItem(name: "authuser", value: "user@example.com"),
            ]
        )
    }

    func testGoogleMeetOpensInChromeMeetAppWhenEnabled() throws {
        let url = try makeURL("https://meet.google.com/abc-defg-hij")
        var chromeAppURL: URL?
        var openedURL: URL?

        MeetingURLOpener.open(
            url,
            authUser: "1",
            canOpenDeepLink: { _ in
                XCTFail("Google Meet URL should not check Teams deep-link handler")
                return false
            },
            openInChromeMeetApp: {
                chromeAppURL = $0
                return true
            },
            openURL: { openedURL = $0 }
        )

        XCTAssertEqual(chromeAppURL?.absoluteString, "https://meet.google.com/abc-defg-hij?authuser=1")
        XCTAssertNil(openedURL, "Should not also open in default browser when Chrome Meet app handles it")
    }

    func testGoogleMeetDoesNotAppendAuthUserForNonMeetProviders() throws {
        let nonMeetURLs = [
            "https://zoom.us/j/123456789",
            "https://acme.webex.com/meet/jane",
            "https://whereby.com/jane",
        ]

        for raw in nonMeetURLs {
            let url = try makeURL(raw)
            var checkedChromeMeet = false
            var openedURL: URL?

            MeetingURLOpener.open(
                url,
                authUser: "user@example.com",
                canOpenDeepLink: { _ in false },
                openInChromeMeetApp: { _ in
                    checkedChromeMeet = true
                    return true
                },
                openURL: { openedURL = $0 }
            )

            XCTAssertFalse(checkedChromeMeet, "Should not invoke Chrome Meet app for non-Meet URL: \(raw)")
            XCTAssertEqual(openedURL, url, "Should not append authuser to non-Meet URL: \(raw)")
        }
    }

    func testRejectsCraftedGoogleMeetLookalikeHostsWithoutOpening() throws {
        let craftedURLs = [
            "https://meet.google.com.example-zoom.us/j/123",
            "https://evil-meet.google.com/abc-defg-hij",
            "https://sub.meet.google.com/abc-defg-hij",
            "https://meet.google.com@evil.com/abc-defg-hij",
            "https://example.com/meet.google.com/abc-defg-hij",
        ]

        for raw in craftedURLs {
            let url = try makeURL(raw)
            var openedURL: URL?

            MeetingURLOpener.open(
                url,
                authUser: "user@example.com",
                canOpenDeepLink: { _ in false },
                openURL: { openedURL = $0 }
            )

            XCTAssertNil(openedURL, "Should reject crafted lookalike URL without opening: \(raw)")
        }
    }

    // MARK: - Microsoft Teams deep-link rewriting

    func testTeamsMicrosoftRewritesSchemeViaURLComponentsWhenAppInstalled() throws {
        let url = try makeURL("https://teams.microsoft.com/l/meetup-join/123")
        var checkedDeepLink: URL?
        var openedURL: URL?

        MeetingURLOpener.open(
            url,
            authUser: "user@example.com",
            canOpenDeepLink: {
                checkedDeepLink = $0
                return true
            },
            openURL: { openedURL = $0 }
        )

        XCTAssertEqual(checkedDeepLink?.absoluteString, "msteams://teams.microsoft.com/l/meetup-join/123")
        XCTAssertEqual(openedURL?.absoluteString, "msteams://teams.microsoft.com/l/meetup-join/123")
    }

    func testTeamsLiveRewritesSchemeWhenAppInstalled() throws {
        let url = try makeURL("https://teams.live.com/meet/931234567890")
        var openedURL: URL?

        MeetingURLOpener.open(
            url,
            canOpenDeepLink: { _ in true },
            openURL: { openedURL = $0 }
        )

        XCTAssertEqual(openedURL?.absoluteString, "msteams://teams.live.com/meet/931234567890")
    }

    func testTeamsRewritesSchemeCaseInsensitively() throws {
        let url = try makeURL("HTTPS://TEAMS.MICROSOFT.COM/l/meetup-join/123")
        var openedURL: URL?

        MeetingURLOpener.open(
            url,
            canOpenDeepLink: { _ in true },
            openURL: { openedURL = $0 }
        )

        let resolved = try XCTUnwrap(openedURL)
        XCTAssertEqual(resolved.scheme, "msteams")
        XCTAssertEqual(resolved.host?.lowercased(), "teams.microsoft.com")
        XCTAssertEqual(resolved.path, "/l/meetup-join/123")
    }

    func testTeamsRewriteDoesNotMutateEmbeddedHTTPSQueryParameters() throws {
        let url = try makeURL("https://teams.microsoft.com/l/meetup-join/123?redirect=https://example.com/callback")
        var openedURL: URL?

        MeetingURLOpener.open(
            url,
            canOpenDeepLink: { _ in true },
            openURL: { openedURL = $0 }
        )

        let resolved = try XCTUnwrap(openedURL)
        let components = try XCTUnwrap(URLComponents(url: resolved, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "msteams")
        XCTAssertEqual(
            components.queryItems,
            [URLQueryItem(name: "redirect", value: "https://example.com/callback")]
        )
    }

    func testTeamsFallsBackToHTTPSWhenAppNotInstalled() throws {
        let url = try makeURL("https://teams.microsoft.com/l/meetup-join/123")
        var openedURL: URL?

        MeetingURLOpener.open(
            url,
            canOpenDeepLink: { _ in false },
            openURL: { openedURL = $0 }
        )

        XCTAssertEqual(openedURL, url)
    }

    func testNonTeamsProviderURLsWithTeamsInPathOrQueryDoNotRewriteToMSTeams() throws {
        let nonTeamsURLs = [
            "https://zoom.us/j/123?next=https://teams.microsoft.com/l/meetup-join/123",
            "https://zoom.us/j/123?next=https://teams.live.com/meet/123",
            "https://acme.webex.com/teams.microsoft.com/l/meetup-join/123",
        ]

        for raw in nonTeamsURLs {
            let url = try makeURL(raw)
            var checkedDeepLink = false
            var openedURL: URL?

            MeetingURLOpener.open(
                url,
                canOpenDeepLink: { _ in
                    checkedDeepLink = true
                    return true
                },
                openURL: { openedURL = $0 }
            )

            XCTAssertFalse(checkedDeepLink, "Should not rewrite non-Teams URL to msteams: \(raw)")
            XCTAssertEqual(openedURL, url, "Should open original https URL unchanged: \(raw)")
        }
    }

    func testRejectsCraftedTeamsLookalikeHostsWithoutOpening() throws {
        let craftedURLs = [
            "https://example.com/teams.microsoft.com/l/meetup-join/123",
            "https://example.com/join?next=https://teams.microsoft.com/l/meetup-join/123",
            "https://example.com/join?next=https://teams.live.com/meet/123",
            "https://teams.microsoft.com.evil.example/l/meetup-join/123",
            "https://evil-teams.live.com/meet/123",
        ]

        for raw in craftedURLs {
            let url = try makeURL(raw)
            var checkedDeepLink = false
            var openedURL: URL?

            MeetingURLOpener.open(
                url,
                canOpenDeepLink: { _ in
                    checkedDeepLink = true
                    return true
                },
                openURL: { openedURL = $0 }
            )

            XCTAssertFalse(checkedDeepLink, "Should not rewrite crafted URL to msteams: \(raw)")
            XCTAssertNil(openedURL, "Should reject crafted untrusted host without opening: \(raw)")
        }
    }

    // MARK: - Scheme and host validation

    func testRejectsNonHTTPSSchemesWithoutOpening() throws {
        let disallowedURLs = [
            "http://meet.google.com/abc-defg-hij",
            "http://teams.microsoft.com/l/meetup-join/123",
            "file:///etc/passwd",
            "msteams://teams.microsoft.com/l/meetup-join/123",
            "javascript:alert(1)",
            "ical://ekevent/12345",
            "customscheme://example.com/join",
        ]

        for raw in disallowedURLs {
            let url = try makeURL(raw)
            var checkedDeepLink = false
            var openedURL: URL?

            MeetingURLOpener.open(
                url,
                authUser: "user@example.com",
                canOpenDeepLink: { _ in
                    checkedDeepLink = true
                    return true
                },
                openURL: { openedURL = $0 }
            )

            XCTAssertFalse(checkedDeepLink, "Should reject non-https URL before deep-link check: \(raw)")
            XCTAssertNil(openedURL, "Should not open non-https URL: \(raw)")
        }
    }

    func testRejectsHTTPSURLWithMissingHost() throws {
        let url = try makeURL("https:///no-host")
        var openedURL: URL?

        MeetingURLOpener.open(
            url,
            canOpenDeepLink: { _ in true },
            openURL: { openedURL = $0 }
        )

        XCTAssertNil(openedURL)
    }
}
