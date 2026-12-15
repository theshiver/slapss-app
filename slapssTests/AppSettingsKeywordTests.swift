//
//  AppSettingsKeywordTests.swift
//  slapssTests
//
//  Regression tests for cached folded exclusion keywords in AppSettings.
//

import Foundation
import XCTest
@testable import slapss

final class AppSettingsKeywordTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.cancetin.slapssTests.keywords.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testEmptyAndWhitespaceKeywordsNeverExclude() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.isAlertExcluded(title: "Team Lunch"))

        settings.alertExcludedKeywords = ["", "   ", "\t"]
        XCTAssertFalse(settings.isAlertExcluded(title: "Team Lunch"))
    }

    func testWordStartCaseAndDiacriticInsensitiveMatching() {
        let settings = AppSettings(defaults: defaults)
        settings.alertExcludedKeywords = ["  Lunch ", "PTO", "Café"]

        XCTAssertTrue(settings.isAlertExcluded(title: "Lunch"))
        XCTAssertTrue(settings.isAlertExcluded(title: "Team lunch"))
        XCTAssertTrue(settings.isAlertExcluded(title: "Lunches with Alice"))
        XCTAssertTrue(settings.isAlertExcluded(title: "Cafe catch-up"))
        XCTAssertTrue(settings.isAlertExcluded(title: "[PTO] Out of office"))

        // Word-start boundary: "pto" must not match mid-word in "Crypto".
        XCTAssertFalse(settings.isAlertExcluded(title: "Crypto sync"))
        XCTAssertFalse(settings.isAlertExcluded(title: "Weekly Standup"))
    }

    func testInitPopulatesFoldedCacheFromUserDefaults() {
        defaults.set(["Focus time", "  Lunch"], forKey: "slapss.alertExcludedKeywords")

        let settings = AppSettings(defaults: defaults)
        XCTAssertTrue(settings.isAlertExcluded(title: "Deep focus time"))
        XCTAssertTrue(settings.isAlertExcluded(title: "LUNCH break"))
        XCTAssertFalse(settings.isAlertExcluded(title: "Sprint Planning"))

        // Updating keywords refreshes the cache immediately.
        settings.alertExcludedKeywords = ["Sprint"]
        XCTAssertFalse(settings.isAlertExcluded(title: "LUNCH break"))
        XCTAssertTrue(settings.isAlertExcluded(title: "Sprint Planning"))
    }
}
