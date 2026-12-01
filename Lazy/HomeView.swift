//
//  HomeView.swift
//  Clicky
//
//  UI4/UI5 — Home as a compact, dark, messenger-style window that grows out
//  of the notch (HeyClicky's layout and flow, rebuilt): a sidebar of conversations — search, + new chat, a
//  pinned Suggestions thread, every chat with avatar / name / unread /
//  last-message preview / time, connected apps, and your account row with
//  info and settings — and a main pane that shows the greeting (Clicky's
//  own character wearing the eyes, a speech pill, "Good evening, …"), an
//  open conversation, Suggestions, or Settings. Original artwork and copy;
//  nothing shipped from the HeyClicky DMG (rule 7).
//

import SwiftUI

/// What the main pane shows.
enum HomePane: Equatable {
    case greeting
    case chat
    case suggestions
    case settings(HomeSettingsTab)
}

/// The screens behind the settings gear.
enum HomeSettingsTab: String, CaseIterable, Identifiable {
    case general
    case clickys
    case skills

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "Settings"
        case .clickys: return "Clickys"
        case .skills: return "Skills"
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape.fill"
        case .clickys: return "person.2.fill"
        case .skills: return "puzzlepiece.extension.fill"
        }
    }
}

struct HomeView: View {
    @ObservedObject var companionManager: CompanionManager
    @ObservedObject var manager: HomeWindowManager
    let onReplayTour: () -> Void

    @State private var pane: HomePane = .greeting
    @State private var searchText = ""

    static let sidebarWidth: CGFloat = 248

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: Self.sidebarWidth)
                .background(HomeWindowTheme.sidebar)

            Rectangle()
                .fill(HomeWindowTheme.divider)
                .frame(width: 1)

            mainPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(HomeWindowTheme.main)
        }
        // Solid base so the 1 pt divider never shows the desktop through.
        .background(HomeWindowTheme.sidebar)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(HomeTheme.fill(0.10), lineWidth: 1)
        )
        .overlay(alignment: .bottomTrailing) {
            HomeResizeGrip(manager: manager)
        }
        .shadow(color: Color.black.opacity(0.45), radius: 30, x: 0, y: 14)
        .padding(HomeWindowManager.shadowMargin)
        // Reveal: mounts collapsed (manager.isOpen starts false in show()),
        // springs to full size once the panel is on screen.
        .scaleEffect(manager.isOpen ? 1 : 0.96, anchor: .top)
        .opacity(manager.isOpen ? 1 : 0)
        .animation(.spring(response: 0.35, dampingFraction: 0.82), value: manager.isOpen)
        .onAppear {
            if companionManager.activeConversationID != nil {
                pane = .chat
            }
            consumeRequestedPane()
        }
        .onChange(of: manager.requestedPane) {
            consumeRequestedPane()
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Top row: the eyes — Clicky's mark.
            HStack(spacing: 8) {
                NotchEyesPairView()
                    .scaleEffect(0.8)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(ClickyTheme.notchBlack))
                Spacer()
            }
            .padding(.top, 2)

            HStack(spacing: 6) {
                HomeSearchField(text: $searchText)
                Button {
                    startNewChat()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(HomeWindowTheme.textSecondary)
                        .frame(width: 28, height: 28)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(HomeWindowTheme.field))
                }
                .buttonStyle(.plain)
                .pointerCursor()
                .help("New chat")
            }

            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 2) {
                    if searchText.isEmpty {
                        suggestionsRow
                    }
                    ForEach(filteredConversations) { conversation in
                        conversationRow(conversation)
                    }
                    if filteredConversations.isEmpty && !searchText.isEmpty {
                        Text("No chats match \"\(searchText)\"")
                            .font(.system(size: 11))
                            .foregroundColor(HomeWindowTheme.textTertiary)
                            .padding(.top, 12)
                    }
                }
            }

            appsStrip

            Rectangle()
                .fill(HomeWindowTheme.divider)
                .frame(height: 1)

            accountRow
        }
        .padding(.horizontal, 10)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private var suggestionsRow: some View {
        let engine = companionManager.proactiveEngine
        let taskSuggestions = companionManager.taskSuggestionsManager.suggestions
        let latestTitle = taskSuggestions.first?.title
            ?? engine.suggestions.first?.title
            ?? "Ideas from Clicky show up here"
        let unread = companionManager.unreadSuggestionCount + taskSuggestions.count
        return Button {
            pane = .suggestions
        } label: {
            HomeThreadRow(
                avatar: ThreadAvatar(tint: Color(hex: "#E8789E"), systemImage: "sparkles"),
                title: "Suggestions",
                preview: latestTitle,
                timeText: "",
                unreadCount: unread,
                isSelected: pane == .suggestions,
                showsUnreadDot: unread > 0
            )
        }
        .buttonStyle(.plain)
        .pointerCursor()
    }

    private func conversationRow(_ conversation: CompanionManager.ChatConversation) -> some View {
        ConversationRowView(
            conversation: conversation,
            isSelected: pane == .chat && companionManager.activeConversationID == conversation.id,
            timeText: Self.timeText(for: conversation.updatedAt),
            onOpen: {
                companionManager.openConversation(id: conversation.id)
                pane = .chat
            },
            onDelete: { deleteConversation(conversation.id) }
        )
    }

    /// Deletes a chat; when it was the one on screen, Home falls back to the greeting.
    private func deleteConversation(_ id: UUID) {
        let wasOpen = companionManager.activeConversationID == id
        companionManager.deleteConversation(id: id)
        if wasOpen && pane == .chat { pane = .greeting }
    }

    /// C10 — connected Mac apps (Calendar, Reminders, …), shown after mail.
    private var connectedLocalApps: [LocalConnector] {
        companionManager.localConnectors.connectedConnectors
    }

    /// Connected mail accounts as small icons, plus a shortcut to connect more.
    private var appsStrip: some View {
        let gmailConnected = companionManager.mailManager.gmailStatus.isConnected
        let outlookConnected = companionManager.mailManager.outlookStatus.isConnected
        let googleConnected = companionManager.googleWorkspace.isConnected
        return Button {
            pane = .settings(.general)
        } label: {
            HStack(spacing: 5) {
                if gmailConnected {
                    appBadge(systemImage: "envelope.fill", tint: Color(hex: "#EA4335"))
                }
                if outlookConnected {
                    appBadge(systemImage: "envelope.badge.fill", tint: Color(hex: "#0A64D6"))
                }
                if googleConnected {
                    appBadge(systemImage: "g.circle.fill", tint: Color(hex: "#4285F4"))
                }
                ForEach(connectedLocalApps) { connector in
                    appBadge(systemImage: connector.systemImage, tint: Color(hex: connector.tint))
                }
                Text(gmailConnected || outlookConnected || googleConnected || !connectedLocalApps.isEmpty ? "+ Apps" : "+ Connect apps")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(HomeWindowTheme.textSecondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Capsule().fill(HomeWindowTheme.field))
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .help("Connected apps")
    }

    private func appBadge(systemImage: String, tint: Color) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 8, weight: .bold))
            .foregroundColor(.white)
            .frame(width: 16, height: 16)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(tint))
    }

    private var accountRow: some View {
        HStack(spacing: 8) {
            ThreadAvatar(
                tint: Color(hex: companionManager.activePersona.accentHex),
                initial: String(Self.userFirstName.first ?? "Y").uppercased(),
                size: 26
            )
            Text(NSFullUserName())
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(HomeWindowTheme.textPrimary)
                .lineLimit(1)
            Spacer()
            iconButton("info.circle", help: "Replay the welcome tour") { onReplayTour() }
            iconButton("gearshape", help: "Settings", isActive: isShowingSettings) {
                pane = .settings(.general)
            }
        }
        .padding(.horizontal, 4)
    }

    private func iconButton(_ systemImage: String, help: String, isActive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(isActive ? HomeWindowTheme.textPrimary : HomeWindowTheme.textSecondary)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .help(help)
    }

    // MARK: - Main pane

    private var mainPane: some View {
        VStack(spacing: 0) {
            mainPaneToolbar
            mainPaneBody
        }
    }

    @ViewBuilder
    private var mainPaneBody: some View {
        switch pane {
        case .greeting:
            VStack {
                Spacer(minLength: 0)
                HomeGreetingView(
                    tint: Color(hex: companionManager.activePersona.accentHex),
                    greeting: HomeGreetingView<NotchEyesPairView>.greeting(firstName: Self.userFirstName),
                    hint: "Hold Control + Option and tell me what to take off your plate.",
                    onPill: { startNewChat() },
                    eyes: { NotchEyesPairView() }
                )
                Spacer(minLength: 0)
            }
        case .chat:
            VStack(spacing: 0) {
                // Live actions that belong above the chat (moved from the
                // retired notch sheet): the walkthrough checklist and the
                // email draft waiting for approval.
                if !companionManager.activeGuideSteps.isEmpty {
                    GuideWalkthroughCard(companionManager: companionManager)
                }
                if let pendingMailDraft = companionManager.mailManager.pendingDraft {
                    DraftApprovalCardView(
                        mailManager: companionManager.mailManager,
                        companionManager: companionManager,
                        draft: pendingMailDraft
                    )
                }
                ChatView(companionManager: companionManager, embeddedInNotchSheet: true)
            }
        case .suggestions:
            HomeSuggestionsPage(engine: companionManager.proactiveEngine)
        case .settings(let tab):
            VStack(spacing: 0) {
                settingsTabs(selected: tab)
                Group {
                    switch tab {
                    case .general:
                        HomeSettingsPage(
                            companionManager: companionManager,
                            mailManager: companionManager.mailManager,
                            onReplayTour: onReplayTour
                        )
                    case .clickys:
                        HomeCompanionsPage(companionManager: companionManager)
                    case .skills:
                        HomeSkillsPage(companionManager: companionManager)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// Top strip of the main pane: a back arrow off the greeting, the
    /// current title, and close.
    private var mainPaneToolbar: some View {
        HStack(spacing: 8) {
            if pane != .greeting {
                iconButton("chevron.left", help: "Back") { pane = .greeting }
            }
            Text(paneTitle)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(HomeWindowTheme.textSecondary)
                .lineLimit(1)
            Spacer()
            iconButton("pencil.tip", help: "Draw on your screen, then ask (Control + Command + P)") {
                companionManager.toggleDrawMode()
            }
            if pane == .chat, let openID = companionManager.activeConversationID {
                ConfirmDeleteButton(label: "Delete chat", help: "Delete this chat") {
                    deleteConversation(openID)
                }
            }
            iconButton("xmark", help: "Close Home") { manager.close() }
        }
        .padding(.horizontal, 10)
        .frame(height: 40)
    }

    private func settingsTabs(selected: HomeSettingsTab) -> some View {
        HStack(spacing: 6) {
            ForEach(HomeSettingsTab.allCases) { tab in
                let isSelected = tab == selected
                Button {
                    pane = .settings(tab)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 10, weight: .semibold))
                        Text(tab.title)
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundColor(isSelected ? .white : HomeWindowTheme.textSecondary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(isSelected ? ClickyTheme.accentBlue : HomeWindowTheme.field))
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    // MARK: - Helpers

    private var isShowingSettings: Bool {
        if case .settings = pane { return true }
        return false
    }

    private var paneTitle: String {
        switch pane {
        case .greeting: return ""
        case .chat:
            let title = companionManager.conversations
                .first { $0.id == companionManager.activeConversationID }?.title ?? ""
            return title.isEmpty ? "New chat" : title
        case .suggestions: return "Suggestions"
        case .settings(let tab): return tab.title
        }
    }

    private var filteredConversations: [CompanionManager.ChatConversation] {
        let sorted = companionManager.conversations.sorted { $0.updatedAt > $1.updatedAt }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return sorted }
        return sorted.filter { conversation in
            conversation.title.lowercased().contains(query)
                || conversation.messages.contains { $0.text.lowercased().contains(query) }
        }
    }

    private func startNewChat() {
        companionManager.beginFreshChat()
        pane = .chat
    }

    /// Applies a pane the window manager asked for (the notch peek, ⌘,).
    private func consumeRequestedPane() {
        guard let requestedPane = manager.requestedPane else { return }
        manager.requestedPane = nil
        pane = requestedPane
    }

    static var userFirstName: String {
        NSFullUserName().split(separator: " ").first.map(String.init) ?? ""
    }

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"
        return formatter
    }()

    /// "18:43" today, "Yesterday", else "Nov 3".
    static func timeText(for date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return clockFormatter.string(from: date) }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return dayFormatter.string(from: date)
    }
}

/// Bottom-right corner grip that resizes the window.
private struct HomeResizeGrip: View {
    let manager: HomeWindowManager

    var body: some View {
        Image(systemName: "line.diagonal")
            .font(.system(size: 10, weight: .semibold))
            .rotationEffect(.degrees(90))
            .foregroundColor(HomeWindowTheme.textTertiary)
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
            .padding(.trailing, 4)
            .padding(.bottom, 4)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { _ in manager.resizeWindow() }
                    .onEnded { _ in manager.endWindowResize() }
            )
            .help("Drag to resize")
    }
}

/// One chat in the sidebar: opens on click; on hover the time gives way to
/// a trash button that asks once before it deletes (right-click → Delete
/// chat still works too).
private struct ConversationRowView: View {
    let conversation: CompanionManager.ChatConversation
    let isSelected: Bool
    let timeText: String
    let onOpen: () -> Void
    let onDelete: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onOpen) {
            HomeThreadRow(
                avatar: ThreadAvatar(
                    tint: ThreadAvatar.tint(for: conversation.id),
                    initial: String(conversation.title.first ?? "C").uppercased()
                ),
                title: conversation.title,
                preview: conversation.messages.last?.text ?? "",
                timeText: isHovered ? "" : timeText,
                isSelected: isSelected
            )
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .overlay(alignment: .topTrailing) {
            if isHovered {
                ConfirmDeleteButton(help: "Delete this chat", onConfirm: onDelete)
                    .padding(.top, 3)
                    .padding(.trailing, 5)
            }
        }
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("Delete chat", role: .destructive, action: onDelete)
        }
    }
}
