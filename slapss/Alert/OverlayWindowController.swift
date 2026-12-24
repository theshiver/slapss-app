//
//  OverlayWindowController.swift
//  slapss
//
//  The full-screen alert window. Covers the entire screen, rises
//  above the menu bar and other apps (including those in fullscreen mode), and
//  appears across all Spaces.
//
//  Why not a SwiftUI Window scene: SwiftUI's window primitives don't expose
//  the screen-saver-level / collection-behavior knobs a true full-screen
//  takeover needs. We host SwiftUI inside an NSWindow we configure manually.
//

import AppKit
import Combine
import SwiftUI

@MainActor
final class OverlayWindowController {
    /// One window per target screen. A single-screen alert holds one entry;
    /// a mirrored alert holds one per connected display.
    private var windows: [OverlayWindow] = []

    /// Whoever was frontmost when the alert appeared, so we can return keyboard
    /// focus to them on dismiss instead of leaving the user's focus stranded.
    private var previousApp: NSRunningApplication?

    /// Observer for live display layout changes (plug/unplug, resolution
    /// change) so a mirrored alert reflows onto the new set of screens while
    /// it's still on screen.
    private var screenChangeObserver: NSObjectProtocol?

    /// Retained while an alert is visible so the screen-change observer can
    /// rebuild the windows from the same parameters.
    private var activePresentation: Presentation?

    /// Everything needed to (re)build the overlay windows.
    private struct Presentation {
        let meeting: MeetingEvent
        let onJoin: () -> Void
        /// Non-nil when the alert is for an EKReminder — shows the Complete
        /// button instead of Join.
        let onComplete: (() -> Void)?
        let onDismiss: () -> Void
        let onSnoozeMinutes: (Int) -> Void
        let onSnoozeUntilEnd: () -> Void
        let mirrorOnAllScreens: Bool
        let lm: LocalizationManager
        /// Color theme captured at fire time — see `AlertView.theme`.
        let theme: AppTheme
        let translucentBackdrop: Bool
        /// Shared by every mirrored window so Return presses the button on
        /// all of them.
        let press = OverlayPressState()
    }

    /// Window-level fades. The card's own choreography lives in `AlertView`.
    private static let fadeInDuration = 0.25
    private static let fadeOutDuration = 0.18

    func show(
        meeting: MeetingEvent,
        onJoin: @escaping () -> Void,
        onComplete: (() -> Void)?,
        onDismiss: @escaping () -> Void,
        onSnoozeMinutes: @escaping (Int) -> Void,
        onSnoozeUntilEnd: @escaping () -> Void,
        mirrorOnAllScreens: Bool,
        lm: LocalizationManager,
        theme: AppTheme,
        translucentBackdrop: Bool
    ) {
        let presentation = Presentation(
            meeting: meeting,
            onJoin: onJoin,
            onComplete: onComplete,
            onDismiss: onDismiss,
            onSnoozeMinutes: onSnoozeMinutes,
            onSnoozeUntilEnd: onSnoozeUntilEnd,
            mirrorOnAllScreens: mirrorOnAllScreens,
            lm: lm,
            theme: theme,
            translucentBackdrop: translucentBackdrop
        )

        // Remember the frontmost app only when an alert isn't already up, so a
        // mid-alert rebuild doesn't capture the overlay itself.
        let isFreshAlert = windows.isEmpty
        if isFreshAlert {
            // Never remember Slapss itself: when a real alert closes the
            // preview just before opening, Slapss can still be frontmost, and
            // restoring focus to ourselves would strand the user in Settings.
            let frontmost = NSWorkspace.shared.frontmostApplication
            previousApp = frontmost == NSRunningApplication.current ? nil : frontmost
        }

        activePresentation = presentation
        buildWindows(for: presentation, animateIn: isFreshAlert)
        registerScreenChangeObserver()

        // Become active *and* key so the overlay actually receives the ESC
        // keypress. For a menu-bar (accessory / LSUIElement) app, a window can't
        // become key from `makeKeyAndOrderFront` alone unless the app itself is
        // active — that's why ESC previously only worked after a manual click on
        // the overlay. Activating is also fitting for a takeover alert, and no
        // Dock icon appears because the app stays an accessory.
        NSApp.activate(ignoringOtherApps: true)
        // The window on the primary screen becomes key (ESC target); the rest
        // just order front so they're visible on their displays.
        let keyWindow = windows.first(where: { $0.screen == NSScreen.main }) ?? windows.first
        if isFreshAlert {
            windows.forEach { $0.alphaValue = 0 }
        }
        keyWindow?.makeKeyAndOrderFront(nil)
        windows.forEach { $0.orderFrontRegardless() }
        if isFreshAlert {
            let fading = windows
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = Self.fadeInDuration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                fading.forEach { $0.animator().alphaValue = 1 }
            }
        }
    }

    func hide() {
        if let observer = screenChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            screenChangeObserver = nil
        }
        activePresentation = nil
        fadeOutAndTearDown()

        // Hand keyboard focus back to whatever the user was in before the alert
        // grabbed it. macOS often does this for an accessory app with no other
        // windows, but restoring it explicitly avoids leaving the user with no
        // focused app after they dismiss.
        previousApp?.activate(options: [])
        previousApp = nil
    }

    // MARK: - Window lifecycle

    /// Build one overlay window per target screen, hosting a fresh AlertView in
    /// each. All windows share the same action closures, so dismissing/joining/
    /// snoozing on any screen runs the same callback — which calls `hide()` and
    /// tears every window down together.
    private func buildWindows(for presentation: Presentation, animateIn: Bool) {
        tearDown(windows)
        windows.removeAll()

        let allScreens = NSScreen.screens
        let targetScreens: [NSScreen] = presentation.mirrorOnAllScreens && !allScreens.isEmpty
            ? allScreens
            : [NSScreen.main].compactMap { $0 }

        for screen in targetScreens {
            let window = makeWindow(frame: screen.frame)

            let rootView = AlertView(
                meeting: presentation.meeting,
                theme: presentation.theme,
                translucentBackdrop: presentation.translucentBackdrop,
                onJoin: presentation.onJoin,
                onComplete: presentation.onComplete,
                onDismiss: presentation.onDismiss,
                onSnoozeMinutes: presentation.onSnoozeMinutes,
                onSnoozeUntilEnd: presentation.onSnoozeUntilEnd,
                animatesIn: animateIn,
                press: presentation.press
            )

            // Host the SwiftUI tree in a view that always fills the window.
            //
            // `NSHostingView`'s default `sizingOptions` (`.standardBounds`) lets
            // the SwiftUI content drive the view's size. When the alert's root
            // collapsed toward its intrinsic (card-sized) bounds, the card was
            // laid out in a small corner frame while the mesh/vignette — which
            // ignore the safe area — kept bleeding to fill the screen. The
            // result was a centred backdrop with the card jammed top-right and
            // clipped off the edge. Clearing `sizingOptions` and pinning the
            // autoresizing mask forces the hosting view to track the full
            // window bounds.
            let hosting = NSHostingView(rootView: rootView.environmentObject(presentation.lm))
            hosting.sizingOptions = []
            window.contentView = hosting
            hosting.autoresizingMask = [.width, .height]
            window.setFrame(screen.frame, display: true)
            hosting.frame = CGRect(origin: .zero, size: screen.frame.size)

            // ESC dismisses the alert — route the window's cancel action to it.
            window.onCancel = presentation.onDismiss
            // Return/Enter triggers the primary action — Complete for
            // reminders, Join for meetings (which itself just dismisses if
            // there's no detected join URL, so this is always safe to wire).
            let primary = presentation.onComplete ?? presentation.onJoin
            window.onPrimaryAction = { [press = presentation.press] in
                // Show the press, then act at once: the exit fade gives the
                // squash time to be seen, so the join is never delayed for it.
                press.primaryPressed = true
                primary()
            }

            windows.append(window)
        }
    }

    /// Order out every window and release its SwiftUI hosting view. `orderOut`
    /// alone keeps the NSHostingView alive in `contentView`, which means
    /// AlertView's 1-second `Timer.publish` and MeshBackground's timeline
    /// keep running off-screen — the dominant background CPU drain once the
    /// user had dismissed an alert. Nulling each `contentView` deallocates
    /// the SwiftUI tree so its timers cease.
    private func tearDown(_ leaving: [OverlayWindow]) {
        for window in leaving {
            window.orderOut(nil)
            window.contentView = nil
        }
    }

    /// Dismiss path: hand the current windows off, fade them, then tear them
    /// down. `windows` is emptied immediately so a `show()` arriving during
    /// the fade (next alert right behind this one) builds fresh windows that
    /// this teardown can't touch. The leaving windows stop taking input at
    /// once, so a second click or ESC during the fade can't fire twice.
    private func fadeOutAndTearDown() {
        let leaving = windows
        windows.removeAll()
        guard !leaving.isEmpty else { return }
        for window in leaving {
            window.ignoresMouseEvents = true
            window.onCancel = nil
            window.onPrimaryAction = nil
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Self.fadeOutDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            leaving.forEach { $0.animator().alphaValue = 0 }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.fadeOutDuration + 0.05))
            self?.tearDown(leaving)
        }
    }

    /// Reflow the overlay if displays are added/removed or rearranged while the
    /// alert is up. Only relevant when mirroring across all screens, but cheap
    /// enough to keep wired for the single-screen case too (NSScreen.main may
    /// change). No-op if no alert is currently presented.
    private func registerScreenChangeObserver() {
        guard screenChangeObserver == nil else { return }
        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let presentation = self.activePresentation else { return }
                self.buildWindows(for: presentation, animateIn: false)
                let keyWindow = self.windows.first(where: { $0.screen == NSScreen.main }) ?? self.windows.first
                keyWindow?.makeKeyAndOrderFront(nil)
                self.windows.forEach { $0.orderFrontRegardless() }
            }
        }
    }

    // MARK: - Window factory

    private func makeWindow(frame: NSRect) -> OverlayWindow {
        let window = OverlayWindow(
            contentRect: frame,
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = false
        window.isMovable = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // The alert is designed dark (dark mesh, white text). Without this
        // the glass card's `.fullScreenUI` material follows a light system
        // appearance and turns pale under white text.
        window.appearance = NSAppearance(named: .darkAqua)

        // Above almost everything, including other apps in fullscreen.
        window.level = .screenSaver

        // Show across all Spaces and on top of fullscreen apps.
        window.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle,
            .stationary,
        ]

        return window
    }
}

// MARK: - Press state

/// Set when Return fires the primary action, so the Join/Complete button
/// shows the same squash a mouse press would. One per alert; never reset,
/// because the alert is torn down right after.
@MainActor
final class OverlayPressState: ObservableObject {
    @Published var primaryPressed = false
}

// MARK: - Overlay window

/// Borderless `.screenSaver`-level window that can still become key so it can
/// capture the ESC keypress. A vanilla borderless `NSWindow` returns `false`
/// from `canBecomeKey`, which would route ESC to whatever app is active instead
/// of dismissing the alert.
final class OverlayWindow: NSWindow {
    var onCancel: (() -> Void)?
    /// Fired on Return/Enter — mirrors the card's primary button (Join or
    /// Complete) so users can act without reaching for the trackpad.
    var onPrimaryAction: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// AppKit sends `cancelOperation(_:)` up the responder chain when the user
    /// presses ESC (or ⌘.) and nothing else handles it.
    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    /// Belt-and-suspenders: if the hosting view swallows the keyDown without
    /// forwarding a cancel action, catch ESC (keyCode 53) and Return
    /// (keyCode 36) / numpad Enter (keyCode 76) here directly.
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53:
            onCancel?()
        case 36, 76:
            onPrimaryAction?()
        default:
            super.keyDown(with: event)
        }
    }
}
