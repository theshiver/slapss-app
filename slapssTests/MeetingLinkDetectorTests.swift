import Foundation
import XCTest
@testable import slapss

@MainActor
final class MeetingLinkDetectorTests: XCTestCase {
    private func found(_ text: String) -> String? {
        MeetingLinkDetector.firstURL(in: text)?.absoluteString
    }

    func testFindsEveryProvider() {
        let links = [
            "https://zoom.us/j/123456789?pwd=abc",
            "https://us02web.zoom.us/j/123456789",
            "https://teams.microsoft.com/l/meetup-join/19%3ameeting/0?context=x",
            "https://teams.live.com/meet/123",
            "https://meet.google.com/abc-defg-hij",
            "https://acme.webex.com/meet/jane",
            "https://acme.my.webex.com/meet/jane",
            "https://whereby.com/jane",
            "https://acme.whereby.com/jane",
            "https://meet.around.co/r/jane",
            "https://telemost.yandex.ru/j/123",
            "https://telemost.360.yandex.com/j/123",
        ]
        for link in links {
            XCTAssertEqual(found("Join here: \(link)."), link)
        }
    }

    func testRejectsLookalikeHosts() {
        let links = [
            "https://evilzoom.us/j/1",
            "https://evil-zoom.us/j/1",
            "https://zoom.us.evil.com/j/1",
            "https://evilwebex.com/meet/1",
            "https://notwhereby.com/1",
            "https://teams.microsoft.com.evil.com/l/1",
            "https://meet.google.com@evil.com/abc",
        ]
        for link in links {
            XCTAssertNil(found(link), link)
        }
    }

    func testLookalikeDoesNotHideTheRealLink() {
        XCTAssertEqual(
            found("https://evilzoom.us/j/1 then https://zoom.us/j/2"),
            "https://zoom.us/j/2"
        )
    }

    func testPlainHTTPLinkIsUpgradedNotDropped() {
        XCTAssertEqual(found("http://zoom.us/j/1"), "https://zoom.us/j/1")
        XCTAssertEqual(found("HTTP://meet.google.com/abc-defg-hij"), "https://meet.google.com/abc-defg-hij")
    }

    func testSkipsProviderAssets() {
        XCTAssertEqual(
            found("https://us06st2.zoom.us/static/1/image/new/ZoomLogo_110_25.png https://zoom.us/j/2"),
            "https://zoom.us/j/2"
        )
    }

    func testUnwrapsSafeLinksAndStillChecksTheInnerHost() {
        let wrap = { (inner: String) in
            "https://eur01.safelinks.protection.outlook.com/?url=\(inner)&data=05"
        }
        XCTAssertEqual(found(wrap("https%3A%2F%2Fzoom.us%2Fj%2F1")), "https://zoom.us/j/1")
        XCTAssertNil(found(wrap("https%3A%2F%2Fevilzoom.us%2Fj%2F1")))
    }
}
