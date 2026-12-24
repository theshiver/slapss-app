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

    /// Closes the preview if it is up. A real alert calls this before it
    /// opens so the fake meeting isn't left underneath it.
    static func dismiss() {
        controller.hide()
    }

    static func show(settings: AppSettings, lm: LocalizationManager) {
        let start = Date().addingTimeInterval(90)
        let meeting = MeetingEvent(
            id: "alert-preview", title: lm["settings.alert.preview.title"], startDate: start,
            endDate: start.addingTimeInterval(30 * 60), location: lm["settings.alert.preview.location"],
            rawDetails: "https://meet.google.com/abc-defg-hij", calendarTitle: "Work",
            calendarColor: nil, source: .eventKit,
            attendees: ["Alex Morgan", "Sam Rivera", "Jordan Lee", "Taylor Kim", "Casey Jones"]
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
            theme: settings.theme,
            translucentBackdrop: settings.translucentAlertBackdrop
        )
    }
}
