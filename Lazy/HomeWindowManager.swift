//
//  HomeWindowManager.swift
//  Clicky
//
//  UI4/UI5 — Home: the compact, dark, messenger-style window that grows out
//  of the notch (HeyClicky's flow). Clicking the notch opens it attached
//  right under the notch on the mouse's screen; it springs down from there
//  (top-anchored scale + fade), resizes from its corner grip evenly around
//  the notch (left and right grow together, the bottom moves down), and
//  remembers its size. ⌘, opens its Settings page. Closes on Esc, the ×, a
//  click outside, or another click on the notch.
//

import AppKit
import SwiftUI
import Combine

/// Borderless panel that can still become key (Home's text fields need it).
private class HomePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class HomeWindowManager: ObservableObject {
    /// Published so HomeView's reveal animation can bind to it, and so the
    /// notch (and everything that steps aside for Home) can mirror it.
    @Published private(set) var isOpen = false

    /// A pane Home should switch to (set by `show(pane:)` and ⌘,);
    /// HomeView consumes and clears it.
    @Published var requestedPane: HomePane?

    /// Set by the app delegate: replays the welcome tour (Settings button).
    var onReplayTour: (() -> Void)?

    private let companionManager: CompanionManager
    private var panel: HomePanel?
    private var keyMonitor: Any?
    private var outsideClickMonitor: Any?

    private static let revealAnimationDuration: TimeInterval = 0.32

    /// Transparent margin around the card so its shadow isn't clipped.
    static let shadowMargin: CGFloat = 14
    private static let defaultCardSize = NSSize(width: 780, height: 500)
    private static let minimumCardSize = NSSize(width: 620, height: 400)
    private static let sizeDefaultsKey = "clickyHomeWindowSize"

    /// Resize bookkeeping (screen coordinates).
    private var resizeStartMouse: NSPoint?
    private var resizeStartFrame: NSRect?

    init(companionManager: CompanionManager) {
        self.companionManager = companionManager
    }

    // MARK: - Public API

    /// Grows Home out of the notch (or re-focuses it), optionally on `pane`.
    func show(pane: HomePane? = nil) {
        if let pane {
            requestedPane = pane
        }
        if isOpen, let panel {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKey()
            return
        }

        guard let targetScreen = homeScreen() else { return }
        let frame = homeFrame(on: targetScreen)

        if panel == nil {
            let newPanel = HomePanel(
                contentRect: frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            newPanel.level = .statusBar
            newPanel.isOpaque = false
            newPanel.backgroundColor = .clear
            newPanel.hasShadow = false
            newPanel.hidesOnDeactivate = false
            newPanel.isReleasedWhenClosed = false
            newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            newPanel.isExcludedFromWindowsMenu = true

            let hostingView = NSHostingView(
                rootView: HomeView(
                    companionManager: companionManager,
                    manager: self,
                    onReplayTour: { [weak self] in
                        self?.onReplayTour?()
                    }
                )
            )
            hostingView.autoresizingMask = [.width, .height]
            hostingView.frame = NSRect(origin: .zero, size: frame.size)
            newPanel.contentView = hostingView
            panel = newPanel
        }

        // Home shouldn't fight the menu-bar panel for attention.
        NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)

        panel?.setFrame(frame, display: true)
        // Mount collapsed, order front, then flip isOpen next tick so the
        // reveal spring actually animates.
        isOpen = false
        panel?.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        panel?.makeKey()

        DispatchQueue.main.async { [weak self] in
            self?.isOpen = true
            NotificationCenter.default.post(name: .clickyNotchSheetDidOpen, object: nil)
        }

        installMonitors()
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        removeMonitors()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.revealAnimationDuration) { [weak self] in
            guard let self, !self.isOpen else { return }
            self.panel?.orderOut(nil)
        }
    }

    // MARK: - Frame

    private func homeScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) ?? NSScreen.main
    }

    /// Centred on the notch, its top tucked right under the notch strip,
    /// at the remembered size (clamped to the screen).
    private func homeFrame(on screen: NSScreen) -> NSRect {
        let margin = Self.shadowMargin
        var cardSize = Self.defaultCardSize
        if let stored = UserDefaults.standard.string(forKey: Self.sizeDefaultsKey) {
            let storedSize = NSSizeFromString(stored)
            if storedSize.width >= Self.minimumCardSize.width, storedSize.height >= Self.minimumCardSize.height {
                cardSize = storedSize
            }
        }
        cardSize.width = min(cardSize.width, screen.frame.width - 40)
        cardSize.height = min(cardSize.height, screen.visibleFrame.height - 30)
        let size = NSSize(width: cardSize.width + margin * 2, height: cardSize.height + margin * 2)
        let notchBottom = NotchChatManager.notchBottomY(on: screen)
        return NSRect(
            x: screen.frame.midX - size.width / 2,
            // The card's top edge sits 4 pt under the notch strip.
            y: notchBottom - 4 + margin - size.height,
            width: size.width,
            height: size.height
        )
    }

    // MARK: - Resize (called from HomeView's corner grip)

    /// Grows from the notch: width changes on both sides at once (it stays
    /// centred), height moves the bottom edge. Reads the mouse in screen
    /// coordinates — SwiftUI's drag translation moves with the window.
    func resizeWindow() {
        guard let panel else { return }
        let mouse = NSEvent.mouseLocation
        if resizeStartMouse == nil {
            resizeStartMouse = mouse
            resizeStartFrame = panel.frame
        }
        guard let startMouse = resizeStartMouse, let startFrame = resizeStartFrame else { return }
        let margin = Self.shadowMargin * 2
        let width = max(startFrame.width + (mouse.x - startMouse.x) * 2, Self.minimumCardSize.width + margin)
        let height = max(startFrame.height - (mouse.y - startMouse.y), Self.minimumCardSize.height + margin)
        let frame = NSRect(
            x: startFrame.midX - width / 2,
            y: startFrame.maxY - height,
            width: width,
            height: height
        )
        panel.setFrame(frame, display: true)
    }

    func endWindowResize() {
        resizeStartMouse = nil
        resizeStartFrame = nil
        guard let panel else { return }
        let margin = Self.shadowMargin * 2
        let cardSize = NSSize(width: panel.frame.width - margin, height: panel.frame.height - margin)
        UserDefaults.standard.set(NSStringFromSize(cardSize), forKey: Self.sizeDefaultsKey)
    }

    // MARK: - Keys & dismissal

    private func installMonitors() {
        removeMonitors()

        // Esc closes; ⌘, opens Settings (only while Home is key).
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor [weak self] in self?.close() }
                return nil
            }
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
               event.charactersIgnoringModifiers == "," {
                Task { @MainActor [weak self] in self?.requestedPane = .settings(.general) }
                return nil
            }
            return event
        }

        // A click anywhere else closes (clicks on our own windows — the
        // notch included — never reach a global monitor).
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let panel = self.panel, self.isOpen else { return }
                if !panel.frame.contains(NSEvent.mouseLocation) {
                    self.close()
                }
            }
        }
    }

    private func removeMonitors() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }
}
