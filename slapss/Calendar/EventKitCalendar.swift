//
//  EventKitCalendar.swift
//  slapss
//
//  Immutable, Sendable value snapshot of an EKCalendar. Constructed inside
//  `EventKitWorker` so non-Sendable `EKCalendar` reference objects never cross
//  actor boundaries or leak into SwiftUI views.
//

import Foundation

nonisolated struct EventKitCalendar: Identifiable, Equatable, Hashable, Sendable {
    /// Stable `EKCalendar.calendarIdentifier`.
    let id: String
    let title: String
    let sourceIdentifier: String
    let sourceTitle: String
    let color: MeetingEvent.ColorRGBA?
}
