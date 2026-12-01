//
//  GlobalPushToTalkShortcutMonitor.swift
//  leanring-buddy
//
//  Captures push-to-talk keyboard shortcuts while makesomething is running in the
//  background. Uses a listen-only CGEvent tap so modifier-only shortcuts like
//  ctrl + option behave more like a real system-wide voice tool.
//

import AppKit
import Combine
import CoreGraphics
import Foundation

final class GlobalPushToTalkShortcutMonitor: ObservableObject {
    let shortcutTransitionPublisher = PassthroughSubject<BuddyPushToTalkShortcut.ShortcutTransition, Never>()

    /// Fires on ctrl+cmd+a — HeyClicky's shortcut for toggling the notch chat.
    /// The key event still passes through to the focused app untouched.
    let chatTogglePublisher = PassthroughSubject<Void, Never>()
    /// S5 — ctrl+cmd+p toggles pen (draw-on-screen) mode.
    let drawModeTogglePublisher = PassthroughSubject<Void, Never>()
    /// S5 — Esc seen system-wide, so pen mode can always be left even when
    /// Clicky isn't the active app (the listen-only tap never swallows it).
    let escapePublisher = PassthroughSubject<Void, Never>()

    private static let chatToggleKeyCode: UInt16 = 0 // "a"
    private static let drawModeToggleKeyCode: UInt16 = 35 // "p"

    private var globalEventTap: CFMachPort?
    private var globalEventTapRunLoopSource: CFRunLoopSource?
    /// Mutated exclusively from the CGEvent tap callback, which runs on
    /// `CFRunLoopGetMain()` and therefore always executes on the main thread.
    /// Tracks which shortcut chords are currently held (ctrl+option for
    /// commands, fn+control for dictation) so press/release transitions stay
    /// paired per chord.
    private var pressedShortcutOptions: Set<BuddyPushToTalkShortcut.ShortcutOption> = []

    deinit {
        stop()
    }

    func start() {
        // If the event tap is already running, don't restart it.
        // Restarting clears pressedShortcutOptions, which would kill
        // the waveform overlay mid-press when the permission poller calls
        // refreshAllPermissions → start() every few seconds.
        guard globalEventTap == nil else { return }

        let monitoredEventTypes: [CGEventType] = [.flagsChanged, .keyDown, .keyUp]
        let eventMask = monitoredEventTypes.reduce(CGEventMask(0)) { currentMask, eventType in
            currentMask | (CGEventMask(1) << eventType.rawValue)
        }

        let eventTapCallback: CGEventTapCallBack = { _, eventType, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }

            let globalPushToTalkShortcutMonitor = Unmanaged<GlobalPushToTalkShortcutMonitor>
                .fromOpaque(userInfo)
                .takeUnretainedValue()

            return globalPushToTalkShortcutMonitor.handleGlobalEventTap(
                eventType: eventType,
                event: event
            )
        }

        guard let globalEventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventMask,
            callback: eventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            print("⚠️ Global push-to-talk: couldn't create CGEvent tap")
            return
        }

        guard let globalEventTapRunLoopSource = CFMachPortCreateRunLoopSource(
            kCFAllocatorDefault,
            globalEventTap,
            0
        ) else {
            CFMachPortInvalidate(globalEventTap)
            print("⚠️ Global push-to-talk: couldn't create event tap run loop source")
            return
        }

        self.globalEventTap = globalEventTap
        self.globalEventTapRunLoopSource = globalEventTapRunLoopSource

        CFRunLoopAddSource(CFRunLoopGetMain(), globalEventTapRunLoopSource, .commonModes)
        CGEvent.tapEnable(tap: globalEventTap, enable: true)
    }

    func stop() {
        pressedShortcutOptions.removeAll()

        if let globalEventTapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), globalEventTapRunLoopSource, .commonModes)
            self.globalEventTapRunLoopSource = nil
        }

        if let globalEventTap {
            CFMachPortInvalidate(globalEventTap)
            self.globalEventTap = nil
        }
    }

    private func handleGlobalEventTap(
        eventType: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if eventType == .tapDisabledByTimeout || eventType == .tapDisabledByUserInput {
            if let globalEventTap {
                CGEvent.tapEnable(tap: globalEventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let eventKeyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let shortcutTransitions = BuddyPushToTalkShortcut.shortcutTransitions(
            for: eventType,
            keyCode: eventKeyCode,
            modifierFlagsRawValue: event.flags.rawValue,
            pressedShortcutOptions: &pressedShortcutOptions
        )

        // ctrl+cmd+a toggles the notch chat — checked on keyDown so it can't
        // collide with the modifier-only push-to-talk shortcuts (flagsChanged).
        if eventType == .keyDown,
           eventKeyCode == Self.chatToggleKeyCode,
           event.flags.contains(.maskCommand),
           event.flags.contains(.maskControl) {
            chatTogglePublisher.send()
        }
        if eventType == .keyDown,
           eventKeyCode == Self.drawModeToggleKeyCode,
           event.flags.contains(.maskCommand),
           event.flags.contains(.maskControl),
           event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            drawModeTogglePublisher.send()
        }
        if eventType == .keyDown, eventKeyCode == 53 {
            escapePublisher.send()
        }

        for shortcutTransition in shortcutTransitions {
            shortcutTransitionPublisher.send(shortcutTransition)
        }

        return Unmanaged.passUnretained(event)
    }
}
