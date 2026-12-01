//
//  GuideStepOverlay.swift
//  Clicky
//
//  M4 B1 (amended — user decision: walkthrough shows ON SCREEN) — floating
//  step card for active [GUIDE:] walkthroughs. Visible while steps exist
//  and Home is CLOSED (Home's chat shows the checklist card while open). Bottom-center of the screen under the pointer,
//  repositioned on show and on every step advance.
//

import AppKit
import Combine
import SwiftUI

@MainActor
final class GuideStepOverlayManager {
    /// Panel size = the hanging card plus a transparent margin for its
    /// shadow and tilt (UI1).
    static let shadowMargin: CGFloat = 20
    static let cardWidth: CGFloat = GuideStepHangingCard.width + shadowMargin * 2
    static let cardHeight: CGFloat = 170
    static let bottomInset: CGFloat = 20

    private weak var companionManager: CompanionManager?
    private weak var notchChatManager: NotchChatManager?
    private var panel: NSPanel?
    private var cancellables: Set<AnyCancellable> = []

    init(companionManager: CompanionManager, notchChatManager: NotchChatManager) {
        self.companionManager = companionManager
        self.notchChatManager = notchChatManager
    }

    /// Subscribes to the walkthrough + sheet state. Called once from
    /// `CompanionManager.start()`. Sinks inherit MainActor from init.
    func startObserving() {
        guard cancellables.isEmpty else { return }

        companionManager?.$activeGuideSteps
            .sink { [weak self] _ in self?.refreshVisibility() }
            .store(in: &cancellables)

        companionManager?.$activeGuideStepIndex
            .sink { [weak self] _ in
                guard let self, self.isShowing else { return }
                self.repositionPanel()
            }
            .store(in: &cancellables)

        notchChatManager?.$isHomeOpen
            .sink { [weak self] _ in self?.refreshVisibility() }
            .store(in: &cancellables)
    }

    private var isShowing: Bool {
        panel?.isVisible ?? false
    }

    private func refreshVisibility() {
        guard let companionManager else { return }
        let shouldShow = !companionManager.activeGuideSteps.isEmpty
            && !(notchChatManager?.isHomeOpen ?? false)
        if shouldShow {
            showPanel()
        } else {
            hidePanel()
        }
    }

    private func showPanel() {
        let panel = ensurePanel()
        repositionPanel()
        panel.orderFrontRegardless()
    }

    private func hidePanel() {
        panel?.orderOut(nil)
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let newPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.cardWidth, height: Self.cardHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.level = .statusBar
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = false
        newPanel.hidesOnDeactivate = false
        newPanel.isReleasedWhenClosed = false
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        newPanel.isExcludedFromWindowsMenu = true
        newPanel.ignoresMouseEvents = false

        if let companionManager {
            let hostingView = NSHostingView(
                rootView: GuideStepCardView(companionManager: companionManager)
            )
            hostingView.frame = NSRect(x: 0, y: 0, width: Self.cardWidth, height: Self.cardHeight)
            newPanel.contentView = hostingView
        }

        panel = newPanel
        return newPanel
    }

    /// Bottom-center of whichever screen contains the pointer — follows the
    /// user as they move between displays during a walkthrough.
    private func repositionPanel() {
        guard let panel else { return }
        let mouseLocation = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        guard let targetScreen else { return }
        let visible = targetScreen.visibleFrame
        let frame = NSRect(
            x: visible.midX - Self.cardWidth / 2,
            y: visible.minY + Self.bottomInset,
            width: Self.cardWidth,
            height: Self.cardHeight
        )
        panel.setFrame(frame, display: true, animate: false)
    }
}

/// On-screen counterpart of Home's GuideWalkthroughCard: current step
/// only, compact header, same next/done button language. Taps speak the
/// outcome line via deliverGuideIntentAndSpeak (same beat as the voice
/// "next"/"done" pre-route).
private struct GuideStepCardView: View {
    @ObservedObject var companionManager: CompanionManager

    private var stepIndex: Int {
        guard !companionManager.activeGuideSteps.isEmpty else { return 0 }
        return min(companionManager.activeGuideStepIndex, companionManager.activeGuideSteps.count - 1)
    }

    var body: some View {
        Group {
            if stepIndex < companionManager.activeGuideSteps.count {
                GuideStepHangingCard(
                    stepNumber: stepIndex + 1,
                    stepCount: companionManager.activeGuideSteps.count,
                    stepText: companionManager.activeGuideSteps[stepIndex].text,
                    onNext: { companionManager.deliverGuideIntentAndSpeak(.advance) },
                    onDone: { companionManager.deliverGuideIntentAndSpeak(.finish) }
                )
                .pointerCursor()
            }
        }
        .padding(GuideStepOverlayManager.shadowMargin)
        .frame(
            width: GuideStepOverlayManager.cardWidth,
            height: GuideStepOverlayManager.cardHeight,
            alignment: .bottom
        )
    }
}
