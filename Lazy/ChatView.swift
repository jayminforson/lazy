//
//  ChatView.swift
//  leanring-buddy
//
//  The chat window's SwiftUI content: a scrollable transcript (user and
//  assistant bubbles), a live-streaming assistant bubble with a typing
//  indicator while the brain generates, and a pill input field. Typed
//  replies are silent — they never go through TTS.
//

import AppKit
import SwiftUI

struct ChatView: View {
    @ObservedObject var companionManager: CompanionManager
    /// True when hosted inside the notch sheet — transparent background,
    /// relaxed minimum size, and the input grabs focus on appear so typing
    /// works the moment the sheet springs open.
    var embeddedInNotchSheet: Bool = false
    @State private var draftMessageText: String = ""
    /// Files picked via the + button, held until the next send.
    @State private var pendingFileAttachments: [CompanionManager.ChatFileAttachment] = []
    @FocusState private var isMessageInputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            transcriptScrollView

            inputRow
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 12)
        }
        .frame(
            minWidth: embeddedInNotchSheet ? 300 : 340,
            minHeight: embeddedInNotchSheet ? 300 : 420
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            Group {
                if embeddedInNotchSheet {
                    Color.clear
                } else {
                    ZStack {
                        ClickyTheme.surface
                        DotGridBackground()
                    }
                }
            }
        )
        .onAppear {
            if embeddedInNotchSheet {
                isMessageInputFocused = true
            }
            consumeComposerDraftRequest()
        }
        .onChange(of: companionManager.composerDraftRequest) {
            consumeComposerDraftRequest()
        }
        .onReceive(NotificationCenter.default.publisher(for: .clickyNotchSheetDidOpen)) { _ in
            if embeddedInNotchSheet {
                isMessageInputFocused = true
            }
        }
    }

    // MARK: - Transcript

    private var transcriptScrollView: some View {
        ScrollViewReader { scrollViewProxy in
            ScrollView {
                LazyVStack(spacing: 8) {
                    if companionManager.chatMessages.isEmpty && !companionManager.chatIsResponding {
                        emptyTranscriptState
                            .padding(.top, 40)
                    }

                    ForEach(Array(companionManager.chatMessages.enumerated()), id: \.element.id) { messageIndex, message in
                        if Self.startsNewTimeGroup(at: messageIndex, in: companionManager.chatMessages) {
                            ChatDayDivider(text: ChatDayDivider.label(for: message.sentAt))
                                .padding(.top, messageIndex == 0 ? 0 : 6)
                        }
                        ChatBubble(text: message.text, isUser: message.role == .user)
                            .id(message.id)
                    }

                    // M8 — the live bubble belongs ONLY to the conversation
                    // whose turn is streaming: a fresh reopen (active nil) or
                    // a switch to another chat must not display an in-flight
                    // reply owned by a different conversation — it appends
                    // there via currentTurnConversationID instead.
                    if companionManager.chatIsResponding,
                       companionManager.currentTurnConversationID == companionManager.activeConversationID {
                        streamingAssistantBubble
                            .id(Self.streamingBubbleAnchorID)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 14)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: companionManager.chatMessages.count) {
                scrollToBottom(scrollViewProxy)
            }
            .onChange(of: companionManager.activeConversationID) {
                // M8 — switching conversations (or reopening fresh) moves the
                // view to the (new) end of the transcript.
                scrollToBottom(scrollViewProxy)
            }
            .onChange(of: companionManager.chatIsResponding) {
                scrollToBottom(scrollViewProxy)
            }
            .onChange(of: companionManager.chatStreamingReplyText) {
                scrollToBottom(scrollViewProxy)
            }
        }
    }

    private var emptyTranscriptState: some View {
        VStack(spacing: 6) {
            Text("what can I help with?")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(ClickyTheme.notchTextPrimary)
            Text("type below, or hold control + option and just talk — I can see your screen")
                .font(.system(size: 11))
                .foregroundColor(ClickyTheme.notchTextTertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
    }

    /// A "Today 9:04 AM" divider opens the transcript and any message that
    /// arrives 30+ minutes after the one before it.
    private static func startsNewTimeGroup(at index: Int, in messages: [CompanionManager.ChatMessage]) -> Bool {
        guard index > 0 else { return true }
        return messages[index].sentAt.timeIntervalSince(messages[index - 1].sentAt) > 30 * 60
    }

    /// Live-updating assistant bubble shown while a typed reply streams in.
    /// Shows typing dots until the first text delta arrives.
    @ViewBuilder
    private var streamingAssistantBubble: some View {
        Group {
            if companionManager.chatStreamingReplyText.isEmpty {
                TypingBubble()
            } else {
                ChatBubble(text: companionManager.chatStreamingReplyText, isUser: false)
            }
        }
        .transition(.opacity)
    }

    // MARK: - Input

    private static let maximumPendingAttachmentCount = 5

    private var inputRow: some View {
        VStack(spacing: 6) {
            skillSuggestionRow

            if !pendingFileAttachments.isEmpty {
                attachmentChipsRow
            }

            if companionManager.isAgentRunActive {
                HStack {
                    Spacer()
                    ClickyPillButton(
                        title: "Stop agents",
                        systemImage: "stop.fill",
                        style: .darkSecondary,
                        action: { companionManager.cancelActiveAgentRun() }
                    )
                    .pointerCursor()
                    .help("Stop every running agent task")
                }
            }

            ChatComposerBar(
                dictationManager: companionManager.buddyDictationManager,
                draftText: $draftMessageText,
                canSend: canSendDraftMessage,
                focus: $isMessageInputFocused,
                onAttach: { presentFileAttachmentPicker() },
                onSend: { sendDraftMessage() }
            )
        }
    }

    /// Tappable chips for files staged to go with the next message.
    private var attachmentChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(pendingFileAttachments) { fileAttachment in
                    HStack(spacing: 5) {
                        Image(systemName: fileAttachment.isImage ? "photo" : "doc.text")
                            .font(.system(size: 10))
                            .foregroundColor(ClickyTheme.notchTextTertiary)

                        Text(fileAttachment.displayName)
                            .font(.system(size: 11))
                            .foregroundColor(ClickyTheme.notchTextSecondary)
                            .lineLimit(1)

                        Button(action: {
                            pendingFileAttachments.removeAll { $0.id == fileAttachment.id }
                        }) {
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(DS.Colors.textTertiary)
                        }
                        .buttonStyle(.plain)
                        .pointerCursor()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(HomeTheme.fill(0.08)))
                    .overlay(
                        Capsule().stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
                    )
                }
            }
        }
    }

    /// Skills whose names match a "/word" draft — one tap completes the draft.
    private var skillMatchesForCurrentDraft: [CompanionManager.UserSkill] {
        let trimmedDraft = draftMessageText.trimmingCharacters(in: .whitespaces)
        guard trimmedDraft.hasPrefix("/") else { return [] }
        let skillQuery = String(trimmedDraft.dropFirst()).lowercased()
        return companionManager.userSkills.filter { userSkill in
            skillQuery.isEmpty ? true : userSkill.name.hasPrefix(skillQuery)
        }
    }

    @ViewBuilder
    private var skillSuggestionRow: some View {
        if draftMessageText.hasPrefix("/"), !skillMatchesForCurrentDraft.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(skillMatchesForCurrentDraft) { userSkill in
                        Button(action: {
                            draftMessageText = "/\(userSkill.name) "
                            isMessageInputFocused = true
                        }) {
                            Text(userSkill.name)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(ClickyTheme.accentBlue)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule().fill(ClickyTheme.accentBlue.opacity(0.16))
                                )
                        }
                        .buttonStyle(.plain)
                        .pointerCursor()
                    }
                }
            }
        }
    }

    private func presentFileAttachmentPicker() {
        let fileOpenPanel = NSOpenPanel()
        fileOpenPanel.allowsMultipleSelection = true
        fileOpenPanel.canChooseDirectories = false
        fileOpenPanel.canChooseFiles = true
        fileOpenPanel.message = "Attach files for Lazy to read"
        guard fileOpenPanel.runModal() == .OK else { return }

        for selectedFileURL in fileOpenPanel.urls {
            let fileAttachment = CompanionManager.ChatFileAttachment(fileURL: selectedFileURL)
            guard !pendingFileAttachments.contains(where: { $0.fileURL == fileAttachment.fileURL }) else {
                continue
            }
            pendingFileAttachments.append(fileAttachment)
            if pendingFileAttachments.count > Self.maximumPendingAttachmentCount {
                pendingFileAttachments.removeFirst(
                    pendingFileAttachments.count - Self.maximumPendingAttachmentCount
                )
            }
        }
        isMessageInputFocused = true
    }

    /// UI3 — "Adjust" on a task card pre-fills the composer.
    private func consumeComposerDraftRequest() {
        guard let requestedDraft = companionManager.composerDraftRequest else { return }
        companionManager.composerDraftRequest = nil
        draftMessageText = requestedDraft
        isMessageInputFocused = true
    }

    private var canSendDraftMessage: Bool {
        !draftMessageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func sendDraftMessage() {
        let trimmedDraftMessageText = draftMessageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDraftMessageText.isEmpty else { return }
        // "/skillname extra words" expands to the skill's prompt plus the
        // extra words; plain messages pass through unchanged.
        let expandedDraftMessageText = companionManager.expandedSkillDraftText(from: trimmedDraftMessageText)
            ?? trimmedDraftMessageText
        let sentFileAttachments = pendingFileAttachments
        draftMessageText = ""
        pendingFileAttachments = []
        companionManager.submitTypedMessage(expandedDraftMessageText, fileAttachments: sentFileAttachments)
    }

    // MARK: - Scrolling

    private static let streamingBubbleAnchorID = "streaming-assistant-bubble"

    private func scrollToBottom(_ scrollViewProxy: ScrollViewProxy) {
        if companionManager.chatIsResponding {
            withAnimation(.easeOut(duration: 0.15)) {
                scrollViewProxy.scrollTo(Self.streamingBubbleAnchorID, anchor: .bottom)
            }
        } else if let lastMessageID = companionManager.chatMessages.last?.id {
            withAnimation(.easeOut(duration: 0.15)) {
                scrollViewProxy.scrollTo(lastMessageID, anchor: .bottom)
            }
        }
    }
}

/// The chat composer with live dictation: the mic button starts the
/// existing push-to-dictate engine in toggle mode and streams the words into
/// the draft; tapping it again stops. Its own view so only the composer
/// re-renders while the dictation state changes.
private struct ChatComposerBar: View {
    @ObservedObject var dictationManager: BuddyDictationManager
    @Binding var draftText: String
    let canSend: Bool
    var focus: FocusState<Bool>.Binding
    let onAttach: () -> Void
    let onSend: () -> Void

    var body: some View {
        ClickyComposer(
            text: $draftText,
            placeholder: "Ask Clicky anything",
            isListening: dictationManager.isRecordingFromMicrophoneButton,
            canSend: canSend,
            focus: focus,
            onMic: toggleDictation,
            onAttach: onAttach,
            onSend: onSend
        )
        .pointerCursor()
    }

    private func toggleDictation() {
        if dictationManager.isRecordingFromMicrophoneButton {
            dictationManager.stopPersistentDictationFromMicrophoneButton()
            return
        }
        let draftBinding = $draftText
        Task {
            await dictationManager.startPersistentDictationFromMicrophoneButton(
                currentDraftText: draftBinding.wrappedValue,
                updateDraftText: { updatedDraft in draftBinding.wrappedValue = updatedDraft },
                submitDraftText: { _ in }
            )
        }
    }
}
