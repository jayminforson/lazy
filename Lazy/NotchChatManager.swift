//
//  NotchChatManager.swift
//  Clicky
//
//  UI5 — the notch, with HeyClicky's flow: a small resting pill hugging the
//  top-centre screen edge (the Clicky eyes, a status dot and an unread
//  badge); HOVER opens a quick peek right under it (Suggestions, recent
//  chats, connected apps) that tucks back in when the pointer leaves; CLICK
//  grows Home out of the notch (Home holds the chat, Suggestions and
//  Settings — the separate chat sheet is gone). The pill lines up with the
//  real notch on notched MacBooks and is a fake notch elsewhere; every
//  window joins all Spaces and floats over full-screen apps.
//

import AppKit
import Combine
import SwiftUI

extension Notification.Name {
    /// Posted after Home finishes opening and becomes key — ChatView
    /// listens to grab input focus (its onAppear fires too early on first
    /// open and never again on reopens).
    static let clickyNotchSheetDidOpen = Notification.Name("clickyNotchSheetDidOpen")
}

@MainActor
final class NotchChatManager: ObservableObject {
    private let companionManager: CompanionManager

    private var pillPanel: NSPanel?
    private var peekPanel: NSPanel?
    private var screenParametersObserver: NSObjectProtocol?
    /// M-notch-fix: space/app-activation tokens that re-front the pill —
    /// defends against the window server burying a statusBar-level panel of
    /// an accessory app after focus changes.
    private var refrontObservers: [NSObjectProtocol] = []

    /// Mirrors Home's open state, so everything that must step aside for
    /// Home (walkthrough card, task cards, agent cards, the peek) can
    /// observe one place.
    @Published private(set) var isHomeOpen = false
    /// True while the quick peek is on screen.
    @Published private(set) var isPeekShowing = false

    private weak var homeWindowManager: HomeWindowManager?
    private var homeOpenCancellable: AnyCancellable?

    /// Hover → peek timing.
    private var peekOpenTask: Task<Void, Never>?
    private var peekTuckTimer: Timer?
    private var pointerLeftAt: Date?
    private static let peekOpenDelay: TimeInterval = 0.18
    private static let peekTuckGrace: TimeInterval = 0.35

    static let quickPeekDefaultsKey = "clickyNotchQuickPeek"
    static var isQuickPeekEnabled: Bool {
        UserDefaults.standard.object(forKey: quickPeekDefaultsKey) as? Bool ?? true
    }

    // Window chrome sizes
    static let pillSize = NSSize(width: 128, height: 34)
    static let peekWidth: CGFloat = 320

    init(companionManager: CompanionManager) {
        self.companionManager = companionManager
        observeScreenParameterChanges()
        observeNotchFrontingEvents()
    }

    deinit {
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
        for refrontObserver in refrontObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(refrontObserver)
        }
    }

    // MARK: - Home bridge

    /// App-delegate wiring: the notch opens this Home window.
    func attachHomeWindow(_ homeWindowManager: HomeWindowManager) {
        self.homeWindowManager = homeWindowManager
        homeOpenCancellable = homeWindowManager.$isOpen
            .receive(on: RunLoop.main)
            .sink { [weak self] isOpen in
                guard let self else { return }
                self.isHomeOpen = isOpen
                if isOpen { self.hidePeek() }
            }
    }

    /// Click on the notch (or the chat hotkey): grow Home out of the notch,
    /// or tuck it back in if it's already open.
    func toggleHome() {
        guard let homeWindowManager else { return }
        if homeWindowManager.isOpen {
            homeWindowManager.close()
        } else {
            openHome(pane: nil)
        }
    }

    /// Opens Home on a specific pane (nil = where it was / the greeting).
    func openHome(pane: HomePane?) {
        hidePeek()
        repositionPill()
        homeWindowManager?.show(pane: pane)
        LazyAnalytics.trackNotchChatOpened()
    }

    /// Opens Home on the chat that's active (UI3 "Adjust" on a task card).
    func openHomeChat() {
        openHome(pane: .chat)
    }

    func closeHome() {
        homeWindowManager?.close()
    }

    /// Shows or hides the notch. Hiding also closes Home and the peek —
    /// used when permissions are revoked or onboarding is replayed.
    func setPillVisible(_ isVisible: Bool) {
        if isVisible {
            showPill()
        } else {
            hidePeek()
            closeHome()
            hidePill()
        }
    }

    // MARK: - Pill

    private func showPill() {
        if pillPanel == nil {
            let newPillPanel = NSPanel(
                contentRect: NSRect(origin: .zero, size: Self.pillSize),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            // M-notch-fix: above .statusBar so neither the menu bar, another
            // app's status-level panels, nor our own Home/agent/guide panels
            // can ever cover the strip.
            newPillPanel.level = .popUpMenu
            newPillPanel.isOpaque = false
            newPillPanel.backgroundColor = .clear
            newPillPanel.hasShadow = false
            newPillPanel.hidesOnDeactivate = false
            newPillPanel.isReleasedWhenClosed = false
            newPillPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            newPillPanel.isExcludedFromWindowsMenu = true

            let pillHostingView = NSHostingView(
                rootView: NotchPillView(
                    companionManager: companionManager,
                    notchChatManager: self,
                    onTap: { [weak self] in self?.toggleHome() },
                    onHoverChanged: { [weak self] isHovering in self?.pillHoverChanged(isHovering) }
                )
            )
            pillHostingView.frame = NSRect(origin: .zero, size: Self.pillSize)
            newPillPanel.contentView = pillHostingView
            pillPanel = newPillPanel
        }
        repositionPill()
        pillPanel?.orderFrontRegardless()
    }

    private func hidePill() {
        pillPanel?.orderOut(nil)
    }

    private func repositionPill() {
        guard let pillPanel, let targetScreen = screenForNotch() else { return }
        let pillOrigin = NSPoint(
            x: targetScreen.frame.midX - Self.pillSize.width / 2,
            // Flush with the top edge so the pill reads as part of the
            // notch / menu bar strip.
            y: targetScreen.frame.maxY - Self.pillSize.height
        )
        pillPanel.setFrame(NSRect(origin: pillOrigin, size: Self.pillSize), display: true)
    }

    /// The bottom edge of the notch strip on `screen` — where things that
    /// hang from the notch (peek, Home, agent cards) start.
    static func notchBottomY(on screen: NSScreen) -> CGFloat {
        screen.frame.maxY - pillSize.height
    }

    private func observeScreenParameterChanges() {
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.repositionPill()
            }
        }
    }

    /// M-notch-fix — re-front the pill whenever the Space changes or the
    /// user switches apps (the moments macOS can leave an accessory app's
    /// panel behind the active app's windows).
    private func observeNotchFrontingEvents() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for notificationName in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            refrontObservers.append(workspaceCenter.addObserver(
                forName: notificationName,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refrontPill()
                }
            })
        }
    }

    private func refrontPill() {
        // Never resurrect an ordered-out pill (permissions revoked /
        // onboarding video).
        guard let pillPanel, pillPanel.isVisible else { return }
        repositionPill()
        pillPanel.orderFrontRegardless()
    }

    // MARK: - Quick peek (hover)

    private func pillHoverChanged(_ isHovering: Bool) {
        if isHovering {
            pointerLeftAt = nil
            guard Self.isQuickPeekEnabled, !isHomeOpen, !isPeekShowing else { return }
            peekOpenTask?.cancel()
            peekOpenTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.peekOpenDelay * 1_000_000_000))
                guard !Task.isCancelled, let self, !self.isHomeOpen else { return }
                self.showPeek()
            }
        } else {
            peekOpenTask?.cancel()
            peekOpenTask = nil
        }
    }

    private func showPeek() {
        guard let screen = screenForNotch() else { return }
        let panel = ensurePeekPanel()
        let height = NotchPeekView.preferredHeight(for: companionManager)
        let frame = NSRect(
            x: screen.frame.midX - Self.peekWidth / 2,
            y: Self.notchBottomY(on: screen) - height + 6,
            width: Self.peekWidth,
            height: height
        )
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        pillPanel?.orderFrontRegardless()
        isPeekShowing = true
        startTuckTimer()
    }

    func hidePeek() {
        peekOpenTask?.cancel()
        peekOpenTask = nil
        peekTuckTimer?.invalidate()
        peekTuckTimer = nil
        pointerLeftAt = nil
        guard isPeekShowing else { return }
        isPeekShowing = false
        peekPanel?.orderOut(nil)
    }

    /// Tucks the peek back in once the pointer has been outside both the
    /// pill and the peek for a short grace period.
    private func startTuckTimer() {
        peekTuckTimer?.invalidate()
        peekTuckTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkPointerForTuck()
            }
        }
    }

    private func checkPointerForTuck() {
        guard isPeekShowing else { return }
        let mouse = NSEvent.mouseLocation
        let isInside = (pillPanel?.frame.insetBy(dx: -4, dy: -4).contains(mouse) ?? false)
            || (peekPanel?.frame.insetBy(dx: -6, dy: -6).contains(mouse) ?? false)
        if isInside {
            pointerLeftAt = nil
            return
        }
        if let pointerLeftAt {
            if Date().timeIntervalSince(pointerLeftAt) >= Self.peekTuckGrace {
                hidePeek()
            }
        } else {
            pointerLeftAt = Date()
        }
    }

    private func ensurePeekPanel() -> NSPanel {
        if let peekPanel { return peekPanel }
        let newPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.peekWidth, height: 300),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.level = .popUpMenu
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = false
        newPanel.hidesOnDeactivate = false
        newPanel.isReleasedWhenClosed = false
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        newPanel.isExcludedFromWindowsMenu = true
        let hostingView = NSHostingView(
            rootView: NotchPeekView(
                companionManager: companionManager,
                onOpen: { [weak self] pane in self?.openHome(pane: pane) }
            )
        )
        hostingView.autoresizingMask = [.width, .height]
        hostingView.frame = newPanel.contentRect(forFrameRect: newPanel.frame)
        newPanel.contentView = hostingView
        peekPanel = newPanel
        return newPanel
    }

    // MARK: - Geometry

    /// The screen the notch targets: wherever the mouse is (so the notch
    /// follows you between monitors), falling back to the main screen.
    func screenForNotch() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouseLocation) } ?? NSScreen.main
    }
}

// MARK: - Pill View

/// The resting notch: a dark pill flush with the top edge, bottom corners
/// rounded, the Clicky eyes on the left (they blink, glance and track the
/// pointer), the unread badge, and a status dot on the right — green while
/// listening, amber while working, blue when idle. Hover peeks; click opens
/// Home.
private struct NotchPillView: View {
    @ObservedObject var companionManager: CompanionManager
    @ObservedObject var notchChatManager: NotchChatManager
    let onTap: () -> Void
    let onHoverChanged: (Bool) -> Void

    private var statusDotColor: Color {
        switch companionManager.notchPillStatus {
        case .idle:
            return DS.Colors.overlayCursorBlue
        case .listening:
            return DS.Colors.success
        case .working:
            return DS.Colors.warning
        }
    }

    /// Things waiting for you: unread suggestions + today's task cards +
    /// agents that need an answer.
    private var unreadCount: Int {
        companionManager.unreadSuggestionCount
            + companionManager.taskSuggestionsManager.suggestions.count
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                NotchEyesPairView()

                Spacer(minLength: 0)

                if unreadCount > 0 {
                    Text(unreadCount > 99 ? "99+" : "\(unreadCount)")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .frame(minWidth: 16, minHeight: 15)
                        .background(Capsule().fill(ClickyTheme.accentBlue))
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                }

                Circle()
                    .fill(statusDotColor)
                    .frame(width: 6, height: 6)
                    .shadow(color: statusDotColor.opacity(0.7), radius: 3)
                    .frame(width: 14, height: 20)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.spring(duration: 0.3), value: unreadCount)
            .background(
                UnevenRoundedRectangle(
                    bottomLeadingRadius: 12,
                    bottomTrailingRadius: 12,
                    style: .continuous
                )
                .fill(ClickyTheme.notchBlack)
                .overlay(
                    UnevenRoundedRectangle(
                        bottomLeadingRadius: 12,
                        bottomTrailingRadius: 12,
                        style: .continuous
                    )
                    .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
                )
                .shadow(color: Color.black.opacity(0.35), radius: 6, x: 0, y: 2)
            )
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .onHover { isHovering in onHoverChanged(isHovering) }
    }
}

// MARK: - Peek View

/// The quick peek that drops from the notch on hover: Suggestions, your
/// newest chats and connected apps, plus a way into Home. Tapping a row
/// grows Home open on it.
private struct NotchPeekView: View {
    @ObservedObject var companionManager: CompanionManager
    let onOpen: (HomePane?) -> Void

    static let maximumChats = 4
    private static let rowHeight: CGFloat = 46

    /// Height that fits the rows actually shown (the panel is sized to it so
    /// no transparent area blocks clicks).
    static func preferredHeight(for companionManager: CompanionManager) -> CGFloat {
        let chatCount = min(companionManager.conversations.count, maximumChats)
        let rows = CGFloat(1 + chatCount)
        return 14 + rows * (rowHeight + 2) + 46 + 14
    }

    private var recentChats: [CompanionManager.ChatConversation] {
        Array(companionManager.conversations.sorted { $0.updatedAt > $1.updatedAt }.prefix(Self.maximumChats))
    }

    var body: some View {
        VStack(spacing: 2) {
            peekRow(
                avatar: ThreadAvatar(tint: Color(hex: "#E8789E"), systemImage: "sparkles"),
                title: "Suggestions",
                preview: companionManager.taskSuggestionsManager.suggestions.first?.title
                    ?? companionManager.proactiveEngine.suggestions.first?.title
                    ?? "Ideas from Clicky show up here",
                timeText: "",
                unread: companionManager.unreadSuggestionCount + companionManager.taskSuggestionsManager.suggestions.count
            ) {
                onOpen(.suggestions)
            }

            ForEach(recentChats) { conversation in
                peekRow(
                    avatar: ThreadAvatar(
                        tint: ThreadAvatar.tint(for: conversation.id),
                        initial: String(conversation.title.first ?? "C").uppercased()
                    ),
                    title: conversation.title,
                    preview: conversation.messages.last?.text ?? "",
                    timeText: HomeView.timeText(for: conversation.updatedAt),
                    unread: 0
                ) {
                    companionManager.openConversation(id: conversation.id)
                    onOpen(.chat)
                }
            }

            HStack(spacing: 8) {
                ClickyPillButton(title: "New chat", systemImage: "plus", style: .darkSecondary) {
                    companionManager.beginFreshChat()
                    onOpen(.chat)
                }
                ClickyPillButton(title: "Draw", systemImage: "pencil.tip", style: .darkSecondary) {
                    companionManager.toggleDrawMode()
                }
                .help("Circle or underline something on screen, then ask (Control + Command + P)")
                Spacer()
                ClickyPillButton(title: "Open Home", style: .darkPrimary) {
                    onOpen(nil)
                }
            }
            .padding(.horizontal, 6)
            .padding(.top, 8)
        }
        .pointerCursor()
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(
            ZStack {
                ClickyTheme.surface
                DotGridBackground()
            }
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 18, bottomTrailingRadius: 18, style: .continuous))
        )
    }

    private func peekRow(
        avatar: ThreadAvatar,
        title: String,
        preview: String,
        timeText: String,
        unread: Int,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HomeThreadRow(
                avatar: avatar,
                title: title,
                preview: preview,
                timeText: timeText,
                unreadCount: unread,
                showsUnreadDot: unread > 0
            )
            .frame(height: Self.rowHeight)
        }
        .buttonStyle(.plain)
    }
}
