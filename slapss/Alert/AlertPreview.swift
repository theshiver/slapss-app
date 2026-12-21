//
//  AlertPreview.swift
//  slapss
//
//  Shows the full-screen alert for a made-up meeting so the user can see how
//  it looks with their current theme and display settings. It has its own
//  window controller and never touches the scheduler, so dismissing or
//  joining it can't affect real alerts or open a real meeting link.
//

import Foundation

@MainActor
enum AlertPreview {
    private static let controller = OverlayWindowController()

    static func show(settings: AppSettings, lm: LocalizationManager) {
        let start = Date().addingTimeInterval(90)
        let meeting = MeetingEvent(
            id: "alert-preview", title: "Design review", startDate: start,
            endDate: start.addingTimeInterval(30 * 60), location: "Room 4B",
            rawDetails: "https://meet.google.com/abc-defg-hij", calendarTitle: "Work",
            calendarColor: nil, source: .eventKit,
            attendees: ["Ada Lovelace", "Grace Hopper", "Alan Turing", "Linus Torvalds", "Margaret Hamilton"]
        )
        let hide = { controller.hide() }
        controller.show(
            meeting: meeting,
            onJoin: hide,
            onComplete: nil,
            onDismiss: hide,
            onSnoozeMinutes: { _ in hide() },
            onSnoozeUntilEnd: hide,
            mirrorOnAllScreens: settings.showAlertOnAllScreens,
            lm: lm,
            theme: settings.theme
        )
    }
}
