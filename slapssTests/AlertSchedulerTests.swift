//
//  AlertSchedulerTests.swift
//  slapssTests
//
//  Regression tests verifying notification tracking, zero steady-state
//  watchdog IPC calls for excluded meetings, single batched cancellation IPC
//  calls for dropped items, and immediate cancellation on filter edits.
//

import Foundation
import XCTest
@testable import slapss

final class AlertSchedulerTests: XCTestCase {
    private final class MockNotificationBackend {
        struct CancelCall: Equatable {
            let leadIDs: Set<String>
            let reminderIDs: Set<String>
        }

        var scheduledLeadIDs: [String] = []
        var scheduledReminderIDs: [String] = []
        var cancelCalls: [CancelCall] = []
        var cancelAllCount = 0

        var backend: AlertScheduler.NotificationBackend {
            AlertScheduler.NotificationBackend(
                scheduleLead: { [weak self] meeting, _, _, _ in
                    self?.scheduledLeadIDs.append(meeting.id)
                },
                scheduleReminder: { [weak self] reminder, _, _ in
                    self?.scheduledReminderIDs.append(reminder.id)
                },
                cancelNotifications: { [weak self] leadIDs, reminderIDs in
                    self?.cancelCalls.append(
                        CancelCall(leadIDs: Set(leadIDs), reminderIDs: Set(reminderIDs))
                    )
                },
                cancelAll: { [weak self] in
                    self?.cancelAllCount += 1
                }
            )
        }

        func resetCounts() {
            scheduledLeadIDs.removeAll()
            scheduledReminderIDs.removeAll()
            cancelCalls.removeAll()
        }
    }

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var retainedSettings: AppSettings?
    private var retainedAggregator: CalendarAggregator?
    private var retainedLM: LocalizationManager?

    override func setUp() {
        super.setUp()
        suiteName = "com.cancetin.slapssTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        retainedSettings = nil
        retainedAggregator = nil
        retainedLM = nil
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func makeMeeting(
        id: String,
        title: String = "Standup",
        startsInMinutes: Double = 60,
        durationMinutes: Double = 30,
        kind: MeetingEvent.Kind = .meeting,
        rsvp: MeetingEvent.RSVP = .accepted
    ) -> MeetingEvent {
        let start = Date().addingTimeInterval(startsInMinutes * 60)
        let end = kind == .reminder ? start : start.addingTimeInterval(durationMinutes * 60)
        return MeetingEvent(
            id: id,
            title: title,
            startDate: start,
            endDate: end,
            location: nil,
            rawDetails: "",
            calendarTitle: "Work",
            calendarColor: nil,
            source: .eventKit,
            attendees: [],
            kind: kind,
            rsvp: rsvp
        )
    }

    private func makeHarness(
        leadTimeMinutes: Int = 15,
        onlyAccepted: Bool = false,
        excludedKeywords: [String] = []
    ) -> (AlertScheduler, CalendarAggregator, AppSettings, MockNotificationBackend) {
        let settings = AppSettings(defaults: defaults)
        settings.leadTimeMinutes = leadTimeMinutes
        settings.onlyAcceptedMeetings = onlyAccepted
        settings.alertExcludedKeywords = excludedKeywords

        let aggregator = CalendarAggregator()
        let lm = LocalizationManager()
        let mock = MockNotificationBackend()
        let scheduler = AlertScheduler(notifications: mock.backend)
        scheduler.attach(aggregator: aggregator, settings: settings, lm: lm)
        retainedSettings = settings
        retainedAggregator = aggregator
        retainedLM = lm
        return (scheduler, aggregator, settings, mock)
    }

    private func flushMainQueue() {
        let expectation = expectation(description: "Main queue flush")
        DispatchQueue.main.async {
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 2.0)
    }

    func testAttachCancelsAllOnce() {
        let (scheduler, aggregator, settings, mock) = makeHarness()
        XCTAssertEqual(mock.cancelAllCount, 1)
        // Idempotent attach does not cancelAll again.
        scheduler.attach(aggregator: aggregator, settings: settings, lm: LocalizationManager())
        XCTAssertEqual(mock.cancelAllCount, 1)
    }

    func testRepeatedWatchdogTicksEmitZeroIPCCallsForExcludedMeetings() {
        let (scheduler, _, _, mock) = makeHarness(
            onlyAccepted: true,
            excludedKeywords: ["Lunch", "PTO"]
        )
        let meetings = [
            makeMeeting(id: "m-tentative", title: "Optional Sync", rsvp: .tentative),
            makeMeeting(id: "m-declined", title: "All Hands", rsvp: .declined),
            makeMeeting(id: "m-lunch", title: "Team Lunch", rsvp: .accepted),
            makeMeeting(id: "m-pto", title: "PTO Afternoon", rsvp: .unknown),
            makeMeeting(id: "m-active", title: "Design Review", rsvp: .accepted),
            makeMeeting(id: "m-unknown", title: "1:1", rsvp: .unknown),
        ]

        // First pass schedules only the non-excluded meetings (fail-open for .unknown).
        scheduler.reschedule(for: meetings)
        XCTAssertEqual(Set(mock.scheduledLeadIDs), ["m-active", "m-unknown"])
        XCTAssertEqual(mock.cancelCalls.count, 0)

        mock.resetCounts()

        // Simulate 10 steady-state 20s watchdog ticks: zero schedule or cancel IPC calls.
        for _ in 0..<10 {
            scheduler.reschedule(for: meetings)
        }
        XCTAssertEqual(mock.scheduledLeadIDs.count, 0)
        XCTAssertEqual(mock.scheduledReminderIDs.count, 0)
        XCTAssertEqual(mock.cancelCalls.count, 0)
    }

    func testDroppedItemsAreCancelledInOneBatchedIPCCall() {
        let (scheduler, _, _, mock) = makeHarness()
        let m1 = makeMeeting(id: "m1", title: "One")
        let m2 = makeMeeting(id: "m2", title: "Two")
        let m3 = makeMeeting(id: "m3", title: "Three")
        let r1 = makeMeeting(id: "r1", title: "Pay rent", startsInMinutes: 45, kind: .reminder)
        let rPast = makeMeeting(id: "r-past", title: "Already due", startsInMinutes: -5, kind: .reminder)

        scheduler.reschedule(for: [m1, m2, m3, r1, rPast])
        XCTAssertEqual(Set(mock.scheduledLeadIDs), ["m1", "m2", "m3"])
        // Only future reminder is scheduled & tracked (matches NotificationManager's guard).
        XCTAssertEqual(mock.scheduledReminderIDs, ["r1"])
        XCTAssertEqual(mock.cancelCalls.count, 0)

        mock.resetCounts()

        // Drop all 5 items at once: expect ONE batched cancel IPC call containing
        // only the 3 tracked leads and 1 tracked future reminder (not r-past).
        scheduler.reschedule(for: [])
        XCTAssertEqual(mock.cancelCalls.count, 1)
        XCTAssertEqual(mock.cancelCalls.first?.leadIDs, ["m1", "m2", "m3"])
        XCTAssertEqual(mock.cancelCalls.first?.reminderIDs, ["r1"])

        // Subsequent tick emits 0 cancel calls.
        mock.resetCounts()
        scheduler.reschedule(for: [])
        XCTAssertEqual(mock.cancelCalls.count, 0)
    }

    func testTogglingOnlyAcceptedMeetingsCancelsImmediatelyInOneBatch() {
        let (scheduler, aggregator, settings, mock) = makeHarness(onlyAccepted: false)
        let meetings = [
            makeMeeting(id: "m-acc", title: "Sprint", rsvp: .accepted),
            makeMeeting(id: "m-unk", title: "Personal", rsvp: .unknown),
            makeMeeting(id: "m-need", title: "Invite", rsvp: .needsAction),
            makeMeeting(id: "m-tent", title: "Maybe", rsvp: .tentative),
            makeMeeting(id: "m-dec", title: "Skipped", rsvp: .declined),
        ]

        aggregator.setUpcomingMeetingsForTesting(meetings)
        XCTAssertEqual(Set(mock.scheduledLeadIDs), ["m-acc", "m-unk", "m-need", "m-tent", "m-dec"])

        mock.resetCounts()

        // Toggle filter on: DispatchQueue.main hop ensures the sink reads the new value.
        settings.onlyAcceptedMeetings = true
        flushMainQueue()

        // Both tentative and declined are cancelled in a single batched IPC call.
        XCTAssertEqual(mock.cancelCalls.count, 1)
        XCTAssertEqual(mock.cancelCalls.first?.leadIDs, ["m-tent", "m-dec"])
        XCTAssertEqual(mock.cancelCalls.first?.reminderIDs, [])

        // Further watchdog ticks emit zero cancel IPC calls.
        mock.resetCounts()
        for _ in 0..<5 {
            scheduler.reschedule(for: meetings)
        }
        XCTAssertEqual(mock.cancelCalls.count, 0)
    }

    func testEditingExcludedKeywordsCancelsImmediatelyInOneBatch() {
        let (scheduler, aggregator, settings, mock) = makeHarness(excludedKeywords: [])
        let meetings = [
            makeMeeting(id: "m-lunch", title: "Team Lunch"),
            makeMeeting(id: "m-focus", title: "Focus Time"),
            makeMeeting(id: "m-sync", title: "Weekly Sync"),
        ]

        aggregator.setUpcomingMeetingsForTesting(meetings)
        XCTAssertEqual(Set(mock.scheduledLeadIDs), ["m-lunch", "m-focus", "m-sync"])

        mock.resetCounts()

        settings.alertExcludedKeywords = ["lunch", "focus"]
        flushMainQueue()

        XCTAssertEqual(mock.cancelCalls.count, 1)
        XCTAssertEqual(mock.cancelCalls.first?.leadIDs, ["m-lunch", "m-focus"])

        mock.resetCounts()
        for _ in 0..<5 {
            scheduler.reschedule(for: meetings)
        }
        XCTAssertEqual(mock.cancelCalls.count, 0)
    }

    func testLeadTimeZeroCancelsPreviouslyScheduledLeadNotifications() {
        let (scheduler, _, settings, mock) = makeHarness(leadTimeMinutes: 15)
        let meetings = [
            makeMeeting(id: "m1", title: "Design"),
            makeMeeting(id: "m2", title: "Retro"),
        ]

        scheduler.reschedule(for: meetings)
        XCTAssertEqual(Set(mock.scheduledLeadIDs), ["m1", "m2"])

        mock.resetCounts()

        settings.leadTimeMinutes = 0
        scheduler.reschedule(for: meetings)

        XCTAssertEqual(mock.scheduledLeadIDs.count, 0)
        XCTAssertEqual(mock.cancelCalls.count, 1)
        XCTAssertEqual(mock.cancelCalls.first?.leadIDs, ["m1", "m2"])

        // Next tick emits 0 cancel calls.
        mock.resetCounts()
        scheduler.reschedule(for: meetings)
        XCTAssertEqual(mock.cancelCalls.count, 0)
    }

    func testDismissCancelsTrackedLeadOnce() {
        let (scheduler, _, _, mock) = makeHarness()
        let meeting = makeMeeting(id: "m1", title: "Standup")

        scheduler.reschedule(for: [meeting])
        XCTAssertEqual(mock.scheduledLeadIDs, ["m1"])

        mock.resetCounts()
        scheduler.dismiss(meeting)
        XCTAssertEqual(mock.cancelCalls.count, 1)
        XCTAssertEqual(mock.cancelCalls.first?.leadIDs, ["m1"])

        // Dismissing again or ticking watchdog emits 0 cancel calls.
        mock.resetCounts()
        scheduler.dismiss(meeting)
        scheduler.reschedule(for: [meeting])
        XCTAssertEqual(mock.cancelCalls.count, 0)
    }
}
