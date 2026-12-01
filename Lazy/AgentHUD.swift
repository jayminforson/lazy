//
//  AgentHUD.swift
//  Clicky
//
//  C8/UI5 — the floating status cards for background agents: one card per
//  run (queued / working / needs you / done / failed / stopped), hanging
//  from the notch in a centred row (HeyClicky's agent cards) — or stacked
//  top-right while the morning task cards occupy the notch. Each card shows the
//  goal, the latest step and elapsed time while working, the outcome when
//  finished, and a stop or dismiss button. The panel exists only while there
//  are cards, and is sized to exactly fit them so it never blocks clicks on
//  the windows around it.
//

import AppKit
import Combine
import SwiftUI

@MainActor
final class AgentHUDWindowManager: ObservableObject {
    static let cardWidth: CGFloat = AgentStatusCard.width
    static let cardHeight: CGFloat = AgentStatusCard.height
    static let cardSpacing: CGFloat = 10
    static let screenInset: CGFloat = 4
    /// Transparent margin inside the panel so the cards' soft shadows aren't
    /// clipped by the window edge (fully transparent pixels click through).
    static let shadowMargin: CGFloat = 18
    /// At most this many cards are drawn; the rest wait their turn.
    static let maximumVisibleCards = 3

    /// UI5 — true: cards hang from the notch in a centred row (HeyClicky's
    /// agent cards); false: the top-right corner stack, used while the
    /// morning task cards occupy the space under the notch.
    @Published private(set) var hangsUnderNotch = true

    private let agentManager: BackgroundAgentManager
    private weak var notchChatManager: NotchChatManager?
    private weak var taskSuggestionsManager: TaskSuggestionsManager?
    private var panel: NSPanel?
    private var cancellables: Set<AnyCancellable> = []

    init(
        agentManager: BackgroundAgentManager,
        notchChatManager: NotchChatManager,
        taskSuggestionsManager: TaskSuggestionsManager
    ) {
        self.agentManager = agentManager
        self.notchChatManager = notchChatManager
        self.taskSuggestionsManager = taskSuggestionsManager
    }

    func startObserving() {
        guard cancellables.isEmpty,
              let notchChatManager,
              let taskSuggestionsManager else { return }
        agentManager.$runs
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        notchChatManager.$isHomeOpen
            .combineLatest(notchChatManager.$isPeekShowing)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        taskSuggestionsManager.$suggestions
            .combineLatest(taskSuggestionsManager.$isPresented)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
    }

    private func refresh() {
        let cardCount = agentManager.runs.count
        let isHomeOpen = notchChatManager?.isHomeOpen ?? false
        let isPeekShowing = notchChatManager?.isPeekShowing ?? false
        // Home and the peek grow into the same spot — the cards step aside.
        guard cardCount > 0, !isHomeOpen, !isPeekShowing else {
            panel?.orderOut(nil)
            return
        }
        let taskCardsShowing = (taskSuggestionsManager?.isPresented ?? false)
            && !(taskSuggestionsManager?.suggestions.isEmpty ?? true)
        hangsUnderNotch = !taskCardsShowing

        let panel = ensurePanel()
        let visibleCardCount = CGFloat(min(cardCount, Self.maximumVisibleCards))
        let mouseLocation = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        guard let targetScreen else { return }

        let frame: NSRect
        if hangsUnderNotch {
            let width = visibleCardCount * Self.cardWidth
                + (visibleCardCount - 1) * Self.cardSpacing
                + Self.shadowMargin * 2
            let height = Self.cardHeight + Self.shadowMargin * 2
            frame = NSRect(
                x: targetScreen.frame.midX - width / 2,
                y: NotchChatManager.notchBottomY(on: targetScreen) - height + Self.shadowMargin - 6,
                width: width,
                height: height
            )
        } else {
            let height = visibleCardCount * Self.cardHeight
                + (visibleCardCount - 1) * Self.cardSpacing
                + Self.shadowMargin * 2
            let width = Self.cardWidth + Self.shadowMargin * 2
            let visibleFrame = targetScreen.visibleFrame
            frame = NSRect(
                x: visibleFrame.maxX - width - Self.screenInset,
                y: visibleFrame.maxY - Self.screenInset - height,
                width: width,
                height: height
            )
        }
        panel.setFrame(frame, display: true, animate: false)
        panel.orderFrontRegardless()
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

        let hostingView = NSHostingView(rootView: AgentHUDView(agentManager: agentManager, hud: self))
        hostingView.frame = newPanel.contentRect(forFrameRect: newPanel.frame)
        hostingView.autoresizingMask = [.width, .height]
        newPanel.contentView = hostingView
        panel = newPanel
        return newPanel
    }
}

private struct AgentHUDView: View {
    @ObservedObject var agentManager: BackgroundAgentManager
    @ObservedObject var hud: AgentHUDWindowManager

    private var visibleRuns: [BackgroundAgentRun] {
        Array(agentManager.runs.prefix(AgentHUDWindowManager.maximumVisibleCards))
    }

    var body: some View {
        Group {
            if hud.hangsUnderNotch {
                HStack(alignment: .top, spacing: AgentHUDWindowManager.cardSpacing) {
                    ForEach(visibleRuns) { run in
                        AgentHUDCard(run: run, agentManager: agentManager)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                VStack(spacing: AgentHUDWindowManager.cardSpacing) {
                    ForEach(visibleRuns) { run in
                        AgentHUDCard(run: run, agentManager: agentManager)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .padding(AgentHUDWindowManager.shadowMargin)
    }
}

/// Maps one live run onto the shared AgentStatusCard (UI1 hanging card).
private struct AgentHUDCard: View {
    @ObservedObject var run: BackgroundAgentRun
    let agentManager: BackgroundAgentManager

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            AgentStatusCard(
                title: run.title,
                status: cardStatus,
                detail: detailText,
                elapsedText: elapsedText,
                onAction: {
                    if run.status.isFinished {
                        agentManager.dismiss(run)
                    } else {
                        agentManager.stop(run)
                    }
                }
            )
        }
        .pointerCursor()
    }

    private var cardStatus: AgentStatusCard.Status {
        switch run.status {
        case .queued: return .queued
        case .running: return .running
        case .waitingForUser: return .needsYou
        case .succeeded: return .done
        case .failed: return .failed
        case .stopped: return .stopped
        }
    }

    private var detailText: String {
        switch run.status {
        case .queued:
            return run.operatesScreen
                ? "Waiting for the screen — another agent is using it."
                : "Waiting to start."
        case .running:
            if run.latestStepLine.isEmpty { return "Getting started…" }
            let step = run.latestStepLine.hasPrefix("→ ")
                ? String(run.latestStepLine.dropFirst(2))
                : run.latestStepLine
            return "Step \(run.stepCount): \(step)"
        case .waitingForUser:
            return run.pendingQuestion ?? "Needs a quick answer — reply by voice or in chat."
        case .succeeded, .failed, .stopped:
            return run.outcomeLine
        }
    }

    private var elapsedText: String {
        guard let startedAt = run.startedAt else { return "queued" }
        let endDate = run.finishedAt ?? Date()
        let seconds = max(0, Int(endDate.timeIntervalSince(startedAt)))
        return seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s"
    }
}
