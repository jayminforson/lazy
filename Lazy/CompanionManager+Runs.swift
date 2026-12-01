//
//  CompanionManager+Runs.swift
//  Clicky
//
//  Agent-run and computer-use (GUI) execution: caps, progress, AX-style step actions, and the system-level input posting helpers.
//  Split from CompanionManager.swift — same type, other file.
//

import AppKit
import AVFoundation
import Combine
import Foundation
import IOKit
import PostHog
import ScreenCaptureKit
import SwiftUI

extension CompanionManager {
    // MARK: - Agent Run Execution (computer-use)

    /// Tool-call cap per agent run (M5 — shared by the unified loop, the
    /// serve fallback, and the legacy GUI fallback): a confused free-tier
    /// model still fails cheap, but 30 is enough to finish real UI walks.
    private static let maximumAgentRunToolCallCount = 30

    /// Wall-clock cap per agent run (M5: 5 minutes); hitting it aborts the
    /// run server-side (bash included) and reports the early stop to the user.
    private static let maximumAgentRunDurationInSeconds: TimeInterval = 300

    /// System prompt for the unified run session (M5.2): file/shell work
    /// AND clicking/typing through the real screen, full access — the only
    /// hard contracts are the screenshot-first UI rule and the one-sentence
    /// spoken-outcome summary. No executor blocks (locked full-unblock
    /// decision); sudo is called out honestly as unable to prompt.
    private static let agentRunSystemPrompt = """
    you're executing a task for clicky, a mac menu bar companion. the user asked for this and you are running it autonomously with real tools. you have full access:
    - bash, read, write, edit — file and shell work of any kind
    - osascript — control apps with AppleScript (Finder, System Events, Spotify, Music, Safari, …)
    - screenshot — capture the cursor screen with amber numbered badges on clickable elements; the result gives pixel dimensions and a legend (badge index → label + coordinates)
    - ui — click (x,y in screenshot pixels), click_element (badge index — prefer it when a badge matches; it works on background windows), type, key, hotkey, scroll
    - wait — pause so the UI can settle
    - ask_user — ask the user one short question and wait for the answer
    rules:
    - you run in the background while the user does other things. ask_user only when you truly can't continue without something only they know, or right before an irreversible step they didn't clearly ask for — never to ask permission for what they already asked, and do every part that doesn't depend on the answer first.
    - take the most direct route: shell commands, AppleScript (app dictionaries, `open -a`, URL schemes and deep links) and file tools first; operate the screen only when nothing else can do the job. one command beats ten clicks.
    - be economical: batch related shell work into one command, don't re-screenshot when nothing changed, and verify once at the end rather than after every step.
    - spotify: `tell application "Spotify" to play track "spotify:track:<id>"` plays any track/album/playlist URI directly; `open "spotify:search:<words>"` opens its search page.
    - for clicking or typing through visible apps: screenshot first, then act; badge indices refresh on every screenshot — re-screenshot when an index goes stale
    - coordinates are screenshot pixels from your latest screenshot, origin top-left
    - after a click that opens something, take another screenshot (or wait) before acting again
    - sudo can't prompt for a password here so it just fails — use user-level commands
    - when the task is done (verify with a screenshot when unsure), reply with ONE short sentence summarizing what you did — it gets spoken aloud to the user
    """

    /// Executes a [AGENT:...] run (and, with `operatesScreen`,
    /// a [GUI:] run): unified direct Claude tool loop first — file/shell
    /// tools plus screenshot/ui/osascript/wait — streaming tool-call
    /// progress into the typed chat console (voice stays quiet apart from
    /// periodic still-working beats), then the outcome. Caps: 30 tool calls
    /// / 5 minutes; user cancellation stops the run. The Claude loop is the
    /// only run brain (the opencode serve fallback and the legacy click loop
    /// it drove were removed): no key or a pre-tool failure ends the run
    /// with an honest outcome line.
    func executeAgentRun(
        goal: String,
        source: ReplySource,
        operatesScreen: Bool = false,
        runID: UUID? = nil
    ) async -> AgentRunOutcome {
        // C8 — runs execute in the background, several at once, so nothing
        // here touches turn-level state (voice state, the busy flag, the
        // "still working" beats are gone — the HUD shows progress). Only a
        // screen-operating run resets the shared AX/screenshot state, and
        // those are serialized by BackgroundAgentManager.
        if operatesScreen {
            activeStepIndexedElements = []
            activeStepScreenshotCapture = nil
        }
        var progressLineCount = 0
        let reportProgress: (String) -> Void = { [weak self] progressLine in
            progressLineCount += 1
            self?.handleAgentRunProgressLine(progressLine, runID: runID)
        }

        let agentRunSourceLabel = source == .voice ? "voice" : "typed"
        LazyAnalytics.trackAgentRunStarted(source: agentRunSourceLabel)
        LazyLatency.mark("agent-run-started")
        let agentRunStartDate = Date()
        print("🤖 Agent run started (\(agentRunSourceLabel)): \(goal)")
        // M10.c — run evidence: every run names itself in brain.log at start
        // and at EVERY exit (the 2026-10-23 drill's runs died with zero
        // trace of why — outcome failures never reached any log).
        BrainLog.line("run: started (\(agentRunSourceLabel)) — \(String(goal.prefix(160)))")

        do {
            // Per-turn tool approval for either path (M5: unified tool set
            // when the direct loop can run, else the serve set) — printed
            // once, caps enforced separately.
            if !ClaudeBrainTransport.loadAPIKey().isEmpty {
                print(ToolGate.unifiedTurnApprovalLogLine)
            }
            // Direct Claude tool-use loop (the only run brain); nil = no key
            // or it failed before any tool. Once it lands its first
            // assistant message it owns the run, so side effects never
            // execute twice.
            let agentRunOutcome: AgentRunOutcome
            // Operating apps on screen ([GUI:] goals) always runs on the smart
            // tier, whatever the chat setting — reading screenshots and
            // picking the right control is exactly where the fast tier fails
            // (brain.log 2026-11-27: two "play this song in Spotify" runs on
            // Haiku burned 17 and 19 tool calls and never finished). Pip's
            // deliberate fast-only identity is the one exception. Shell/file
            // [AGENT:] runs keep the normal tier.
            let runTier: String
            if operatesScreen, activePersonaID != LazyPersona.pipID {
                runTier = "smart"
                BrainLog.line("route: smart · GUI run (screen operation always uses the smart tier)")
            } else {
                runTier = resolvedModelChoice(for: goal, isRun: true)
            }
            if let directAgentOutcome = try await ClaudeAgentToolLoop.run(
                goal: goal,
                systemPrompt: Self.agentRunSystemPrompt,
                semanticModelChoice: runTier,
                maximumToolCallCount: Self.maximumAgentRunToolCallCount,
                maximumDurationInSeconds: Self.maximumAgentRunDurationInSeconds,
                uiToolHandler: { [weak self] toolName, argumentsJSON in
                    guard let self else { return (text: "error: companion is gone", imageData: nil) }
                    if toolName == "ask_user" {
                        return (text: await self.askUserForBackgroundAgent(runID: runID, argumentsJSON: argumentsJSON), imageData: nil)
                    }
                    return await self.executeUnifiedUITool(name: toolName, argumentsJSON: argumentsJSON)
                },
                onToolProgress: reportProgress
            ) {
                agentRunOutcome = directAgentOutcome
            } else if ClaudeBrainTransport.loadAPIKey().isEmpty {
                // Runs need the Claude brain: the opencode serve link and the
                // legacy click loop it drove were removed (user decision).
                BrainLog.line("run: no Claude key — runs need the Claude brain")
                agentRunOutcome = AgentRunOutcome(
                    finalSummaryText: "",
                    toolCallCount: 0,
                    didStopEarly: false,
                    earlyStopReason: nil,
                    failureDescription: "I need my Claude key to do that — add it, then ask me again"
                )
            } else {
                // The key exists but the direct loop failed before its first
                // tool (network, overload) — there is no other run brain.
                BrainLog.line("run: direct Claude loop failed before its first tool — no fallback run brain")
                agentRunOutcome = AgentRunOutcome(
                    finalSummaryText: "",
                    toolCallCount: 0,
                    didStopEarly: false,
                    earlyStopReason: nil,
                    failureDescription: "couldn't reach my brain to do that — try again in a moment"
                )
            }
            let agentRunDurationMilliseconds = Int(Date().timeIntervalSince(agentRunStartDate) * 1000)
            if agentRunOutcome.failureDescription == nil {
                LazyAnalytics.trackAgentRunCompleted(
                    durationMilliseconds: agentRunDurationMilliseconds,
                    toolCallCount: agentRunOutcome.toolCallCount
                )
            } else {
                LazyAnalytics.trackAgentRunAborted(reason: "error")
            }
            LazyLatency.mark("agent-run-finished")
            print("🤖 Agent run finished: \(agentRunOutcome.toolCallCount) tool call(s), \(agentRunDurationMilliseconds)ms, stoppedEarly=\(agentRunOutcome.didStopEarly)")
            // M10.c — one line names success OR failure; a failed run's
            // description finally reaches evidence (before this, failures
            // were spoken and printed to the console only).
            if let runFailureDescription = agentRunOutcome.failureDescription {
                BrainLog.line("run: FAILED after \(agentRunOutcome.toolCallCount) tool call(s) in \(agentRunDurationMilliseconds)ms — \(String(runFailureDescription.prefix(300)))")
            } else {
                BrainLog.line("run: finished — \(agentRunOutcome.toolCallCount) tool call(s) in \(agentRunDurationMilliseconds)ms, stoppedEarly=\(agentRunOutcome.didStopEarly) · \(String(agentRunOutcome.finalSummaryText.prefix(120)))")
            }
            return agentRunOutcome
        } catch is CancellationError {
            // A new interaction interrupted the run (PTT re-press, typed
            // message, Stop button) — the client already aborted it
            // server-side so bash stopped too.
            LazyAnalytics.trackAgentRunAborted(reason: "cancelled")
            BrainLog.line("run: cancelled after \(progressLineCount) tool call(s)")
            return AgentRunOutcome(
                finalSummaryText: "",
                toolCallCount: progressLineCount,
                didStopEarly: true,
                earlyStopReason: "cancelled",
                failureDescription: nil
            )
        } catch {
            LazyAnalytics.trackAgentRunAborted(reason: "error")
            LazyAnalytics.trackResponseError(error: "agent: \(error.localizedDescription)")
            recordLastError("agent run failed — \(String(error.localizedDescription.prefix(160)))")
            BrainLog.line("run: threw after \(progressLineCount) tool call(s) — \(String(error.localizedDescription.prefix(300)))")
            return AgentRunOutcome(
                finalSummaryText: "",
                toolCallCount: progressLineCount,
                didStopEarly: false,
                earlyStopReason: nil,
                failureDescription: error.localizedDescription
            )
        }
    }

    /// One user-facing outcome line from a run outcome (failure / early
    /// stop / summary) — shared by respond's run branch and the M5.3
    /// confirmation path so both word it identically.
    static func agentRunOutcomeLine(_ agentRunOutcome: AgentRunOutcome) -> String {
        if let failureDescription = agentRunOutcome.failureDescription {
            return "The agent run failed: \(failureDescription)"
        }
        if agentRunOutcome.didStopEarly {
            let stopReasonText = agentRunOutcome.earlyStopReason ?? "was stopped"
            return "I stopped the agent run — \(stopReasonText) after \(agentRunOutcome.toolCallCount) steps."
        }
        if agentRunOutcome.finalSummaryText.isEmpty {
            return "Done."
        }
        return agentRunOutcome.finalSummaryText
    }

    /// Routes one agent-run tool progress line: appended to the run's line
    /// array (feeds caps, stop detection, and outcome step counts) and logged
    /// to the console — but never shown in the chat bubble or transcript
    /// (locked UX: runs display plan + outcome only).
    private func handleAgentRunProgressLine(_ progressLine: String, runID: UUID?) {
        if let runID {
            backgroundAgentManager.noteProgress(progressLine, for: runID)
        }
        print("🤖 Agent run: \(progressLine)")
    }

    /// Cancels the in-flight agent run (Stop button, "stop" voice command,
    /// or a new interaction). Cancelling propagates into the Claude tool
    /// loop, which stops at its next tool boundary.
    func cancelActiveAgentRun() {
        guard isAgentRunActive else { return }
        backgroundAgentManager.stopAll()
        print("🤖 Agent runs stopped by user")
    }

    // MARK: - C8 Background agents

    /// Wires the scheduler to the run engine and the delivery path, and
    /// starts the HUD. Called once from `start()`.
    func configureBackgroundAgents() {
        backgroundAgentManager.executeRun = { [weak self] run in
            guard let self else {
                return AgentRunOutcome(
                    finalSummaryText: "",
                    toolCallCount: 0,
                    didStopEarly: false,
                    earlyStopReason: nil,
                    failureDescription: "the companion is gone"
                )
            }
            return await self.executeAgentRun(
                goal: run.goal,
                source: run.source,
                operatesScreen: run.operatesScreen,
                runID: run.id
            )
        }
        backgroundAgentManager.onRunFinished = { [weak self] run in
            self?.deliverBackgroundAgentOutcome(run)
        }
        backgroundAgentManager.onRunNeedsInput = { [weak self] run in
            self?.deliverBackgroundAgentQuestion(run)
        }
        backgroundAgentManager.onActiveRunCountChanged = { [weak self] activeRunCount in
            self?.isAgentRunActive = activeRunCount > 0
        }
        agentHUD.startObserving()
    }

    /// UI3 — wires the morning task cards: the planner's context, Do it →
    /// background agent, Adjust → the chat with the job pre-filled.
    func configureTaskSuggestions() {
        taskSuggestionsManager.contextProvider = { [weak self] in
            self?.taskSuggestionContext() ?? ""
        }
        taskSuggestionsManager.onDoIt = { [weak self] suggestion in
            BrainLog.line("suggestions: do it — \(suggestion.title.prefix(80))")
            self?.launchBackgroundAgent(
                goal: suggestion.goal,
                planText: suggestion.title,
                operatesScreen: suggestion.operatesScreen,
                source: .typed
            )
        }
        taskSuggestionsManager.onAdjust = { [weak self] suggestion in
            guard let self else { return }
            BrainLog.line("suggestions: adjust — \(suggestion.title.prefix(80))")
            self.composerDraftRequest = "Do this, but change it first — \(suggestion.title) (\(suggestion.goal)). Change: "
            self.notchChatManager.openHomeChat()
        }
        proactiveEngine.onMorningWindowOpen = { [weak self] in
            self?.taskSuggestionsManager.morningWindowOpened()
        }
        taskSuggestionsPanel.startObserving()
    }

    /// What the planner may ground jobs in: today's date, recent mail, the
    /// sticky board and overdue routines. Nothing else leaves the Mac.
    private func taskSuggestionContext() -> String {
        var sections = ["today: \(Self.currentDateDescription()), \(Self.localTimeNowDescription())."]
        if let mailBlock = mailManager.mailAwarenessBlock() {
            sections.append(mailBlock)
        }
        let todoLines = mailManager.boardTodos().prefix(10).map { "- \($0.title)" }
        if !todoLines.isEmpty {
            sections.append("open todos on the user's sticky board:\n" + todoLines.joined(separator: "\n"))
        }
        let reminderLines = mailManager.boardReminders().prefix(10).map { "- \($0.title)" }
        if !reminderLines.isEmpty {
            sections.append("reminders on the board:\n" + reminderLines.joined(separator: "\n"))
        }
        let overdueRoutineLines = proactiveEngine.routines
            .filter { $0.isOverdue() }
            .prefix(5)
            .map { "- \($0.name) (was due \($0.overdueLabel()))" }
        if !overdueRoutineLines.isEmpty {
            sections.append("overdue routines:\n" + overdueRoutineLines.joined(separator: "\n"))
        }
        // Only the date line means there's nothing to ground a job in.
        return sections.count > 1 ? sections.joined(separator: "\n\n") : ""
    }

    /// Hands a run to the scheduler, tied to the conversation it came from.
    func launchBackgroundAgent(goal: String, planText: String, operatesScreen: Bool, source: ReplySource) {
        backgroundAgentManager.launch(
            goal: goal,
            planText: planText,
            operatesScreen: operatesScreen,
            source: source,
            conversationID: currentTurnConversationID ?? activeConversationID
        )
    }

    /// Delivers a finished run: typed runs post their outcome into the
    /// conversation they came from; voice runs speak it as soon as Clicky
    /// is idle (never over the user or over another reply). A run the user
    /// stopped says nothing — they already know.
    func deliverBackgroundAgentOutcome(_ run: BackgroundAgentRun) {
        guard run.status != .stopped else { return }
        switch run.source {
        case .typed:
            appendChatMessage(role: .assistant, text: run.outcomeLine, toConversation: run.conversationID)
        case .voice:
            pendingAgentAnnouncements.append(run.outcomeLine)
            speakPendingAgentAnnouncementsWhenIdle()
        case .scheduled:
            break
        }
    }

    /// The ask_user tool: pauses the run on its question (HUD card turns
    /// amber, "Ping"), delivers the question the way the run was launched
    /// (typed → into its chat; voice → spoken when Clicky is idle), and
    /// waits for the user's next message to answer it (routed in
    /// `respond()`, right after the risk-gate yes/no).
    func askUserForBackgroundAgent(runID: UUID?, argumentsJSON: String) async -> String {
        let arguments = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any]
        let question = (arguments?["question"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let runID, !question.isEmpty else {
            return "(ask_user needs a question — choose the safest sensible option, or stop and explain what you need)"
        }
        return await backgroundAgentManager.waitForAnswer(runID: runID, question: question)
    }

    /// Puts a paused run's question in front of the user.
    func deliverBackgroundAgentQuestion(_ run: BackgroundAgentRun) {
        guard let question = run.pendingQuestion else { return }
        switch run.source {
        case .typed:
            appendChatMessage(
                role: .assistant,
                text: "Question while working on \"\(run.title)\": \(question)",
                toConversation: run.conversationID
            )
        case .voice:
            pendingAgentAnnouncements.append(question)
            speakPendingAgentAnnouncementsWhenIdle()
        case .scheduled:
            break
        }
    }

    /// True while Clicky is listening, thinking, talking, or mid-typed-reply.
    private var isCompanionBusy: Bool {
        voiceState != .idle
            || chatIsResponding
            || buddyDictationManager.isDictationInProgress
            || elevenLabsTTSClient.isPlaying
    }

    private static let agentAnnouncementWaitLimitInSeconds: TimeInterval = 120

    private func speakPendingAgentAnnouncementsWhenIdle() {
        guard agentAnnouncementTask == nil else { return }
        agentAnnouncementTask = Task { [weak self] in
            let waitStartedAt = Date()
            while let self, !self.pendingAgentAnnouncements.isEmpty {
                if self.isCompanionBusy {
                    // Busy for too long: the HUD card still carries the
                    // outcome, so stale announcements are dropped, not
                    // blurted out minutes later.
                    if Date().timeIntervalSince(waitStartedAt) > Self.agentAnnouncementWaitLimitInSeconds {
                        BrainLog.line("agents: dropped \(self.pendingAgentAnnouncements.count) spoken outcome(s) — Clicky stayed busy")
                        self.pendingAgentAnnouncements.removeAll()
                        break
                    }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }
                let announcement = self.pendingAgentAnnouncements.removeFirst()
                await self.speakOutcomeLine(announcement)
                // Hold the queue until this line finishes playing.
                while self.elevenLabsTTSClient.isPlaying {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
                if self.voiceState == .responding {
                    self.voiceState = .idle
                }
            }
            self?.agentAnnouncementTask = nil
        }
    }

    // MARK: - M5.2 Unified UI Tools (screenshot / ui / osascript / wait)

    /// Executes one unified-loop UI tool on the main actor: badged screen
    /// capture, synthetic input posting, AppleScript, or a settle wait.
    /// Returns the tool-result text plus, for screenshot, the grounded JPEG
    /// the loop attaches as a vision message.
    func executeUnifiedUITool(name: String, argumentsJSON: String) async -> (text: String, imageData: Data?) {
        guard let arguments = try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any] else {
            return (text: "error: arguments were not valid JSON", imageData: nil)
        }
        switch name {
        case "screenshot":
            return await captureUnifiedScreenshotResult()
        case "ui":
            let actionResultText = await executeUnifiedUIAction(arguments)
            return (text: actionResultText, imageData: nil)
        case "osascript":
            guard let script = arguments["script"] as? String, !script.isEmpty else {
                return (text: "error: missing script", imageData: nil)
            }
            guard let scriptOutput = await Self.runCommand(
                "/usr/bin/osascript",
                arguments: ["-e", script]
            ) else {
                return (text: "error: osascript failed (non-zero exit, timeout, or launch failure)", imageData: nil)
            }
            return (text: scriptOutput.isEmpty ? "(no output)" : scriptOutput, imageData: nil)
        case "wait":
            let requestedSeconds = (arguments["seconds"] as? Double) ?? 1.0
            let clampedSeconds = min(max(requestedSeconds, 0.1), 10.0)
            try? await Task.sleep(nanoseconds: UInt64(clampedSeconds * 1_000_000_000))
            return (text: "waited \(String(format: "%.1f", clampedSeconds))s", imageData: nil)
        default:
            return (text: "error: unknown tool '\(name)'", imageData: nil)
        }
    }

    /// The screenshot tool: fresh cursor-screen capture, AX badge index,
    /// badges burned into the JPEG, legend returned as text. Stores the
    /// capture + index that ui actions resolve against.
    private func captureUnifiedScreenshotResult() async -> (text: String, imageData: Data?) {
        do {
            let screenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()
            guard let cursorScreenCapture = screenCaptures.first(where: { $0.isCursorScreen }) else {
                return (text: "error: no screen capture", imageData: nil)
            }
            // M10.b: the AX walk runs off the main actor (busy target apps
            // can no longer freeze the UI mid-run).
            let indexedElements = await AXElementIndexer.indexElements(capture: cursorScreenCapture)
            activeStepIndexedElements = indexedElements
            activeStepScreenshotCapture = cursorScreenCapture
            let groundedImageData = AXElementIndexer.overlayBadges(
                on: cursorScreenCapture.imageData,
                elements: indexedElements,
                capture: cursorScreenCapture
            )
            var resultLines = [
                "screenshot \(cursorScreenCapture.screenshotWidthInPixels)x\(cursorScreenCapture.screenshotHeightInPixels) pixels, origin top-left — use these pixel coordinates for ui actions"
            ]
            if indexedElements.isEmpty {
                resultLines.append("no AX badges on this screen — click via coordinates")
            } else {
                resultLines.append(AXElementIndexer.legendText(for: indexedElements))
            }
            print("🖥 Unified screenshot: \(indexedElements.isEmpty ? "0" : "\(indexedElements.count)") badges")
            return (text: resultLines.joined(separator: "\n"), imageData: groundedImageData)
        } catch {
            return (text: "error: screen capture failed — \(error.localizedDescription)", imageData: nil)
        }
    }

    /// The ui tool: one synthetic-input action against the latest
    /// screenshot's coordinate space / badge index, then a short settle so
    /// the next screenshot sees a stable screen (mirrors the legacy 500 ms
    /// step settle at a lighter weight).
    private func executeUnifiedUIAction(_ arguments: [String: Any]) async -> String {
        guard let actionName = arguments["action"] as? String else {
            return "error: missing action"
        }
        let actionResultText: String
        switch actionName {
        case "click":
            guard let xCoordinate = arguments["x"] as? Int, let yCoordinate = arguments["y"] as? Int else {
                return "error: click needs x and y (screenshot pixels from your latest screenshot)"
            }
            guard let latestCapture = activeStepScreenshotCapture else {
                return "error: take a screenshot first — click coordinates convert against it"
            }
            let globalClickLocation = computerUseGlobalLocation(
                screenshotPixelX: CGFloat(xCoordinate),
                screenshotPixelY: CGFloat(yCoordinate),
                screenCapture: latestCapture
            )
            postMouseClick(at: globalClickLocation)
            print("🖥 Unified ui click screenshot (\(xCoordinate), \(yCoordinate)) → global (\(Int(globalClickLocation.x)), \(Int(globalClickLocation.y)))")
            actionResultText = "clicked (\(xCoordinate), \(yCoordinate))"
        case "click_element":
            guard let elementIndex = arguments["element"] as? Int else {
                return "error: click_element needs element (badge index from the latest legend)"
            }
            guard let indexedElement = activeStepIndexedElements.first(where: { $0.index == elementIndex }) else {
                return "error: badge \(elementIndex) is not in the latest screenshot — take a fresh screenshot first"
            }
            let didPress = await AXElementIndexer.performPress(indexedElement.element)
            guard didPress else {
                return "error: AXPress on badge \(elementIndex) (\(indexedElement.role) '\(indexedElement.title)') was rejected"
            }
            print("🖥 Unified ui press badge \(elementIndex) (\(indexedElement.role) '\(indexedElement.title)')")
            actionResultText = "pressed badge \(elementIndex) (\(indexedElement.role) '\(indexedElement.title)')"
        case "type":
            guard let typedText = arguments["text"] as? String else {
                return "error: type needs text"
            }
            postComputerUseTypedText(typedText)
            print("🖥 Unified ui typed \(typedText.prefix(80))")
            actionResultText = "typed \"\(typedText.prefix(120))\""
        case "key":
            guard let keyName = arguments["key"] as? String,
                  Self.computerUseKeyCodeByKeyNames[keyName.lowercased()] != nil else {
                return "error: key must be one of: return, tab, escape, space, delete, forwarddelete, arrowup, arrowdown, arrowleft, arrowright, home, end, pageup, pagedown"
            }
            postComputerUseKeyPress(keyName: keyName)
            print("🖥 Unified ui key \(keyName)")
            actionResultText = "pressed key \(keyName)"
        case "hotkey":
            guard let keyNames = (arguments["keys"] as? [String])?.map({ $0.lowercased() }),
                  !keyNames.isEmpty,
                  let mainKeyName = keyNames.last,
                  Self.computerUseKeyCodeByKeyNames[mainKeyName] != nil
                    || Self.computerUseModifierKeyCodes[mainKeyName] != nil else {
                return "error: hotkey needs keys like [\"cmd\",\"s\"] (modifiers: cmd, shift, option, control)"
            }
            postComputerUseHotKey(keyNames: keyNames)
            print("🖥 Unified ui hotkey \(keyNames.joined(separator: "+"))")
            actionResultText = "pressed \(keyNames.joined(separator: "+"))"
        case "scroll":
            guard let deltaX = arguments["dx"] as? Int, let deltaY = arguments["dy"] as? Int else {
                return "error: scroll needs dx and dy (positive dy scrolls down)"
            }
            postComputerUseScroll(deltaX: deltaX, deltaY: deltaY)
            print("🖥 Unified ui scroll (\(deltaX), \(deltaY))")
            actionResultText = "scrolled (\(deltaX), \(deltaY))"
        default:
            return "error: unknown ui action '\(actionName)'"
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        return actionResultText
    }

    // MARK: - CGEvent helpers (used by the unified ui tool)

    /// Screenshot pixel coords → AppKit global coords — the same scale/flip
    /// math element pointing uses (POINT tags).
    private func computerUseGlobalLocation(
        screenshotPixelX: CGFloat,
        screenshotPixelY: CGFloat,
        screenCapture: CompanionScreenCapture
    ) -> CGPoint {
        let screenshotWidth = CGFloat(screenCapture.screenshotWidthInPixels)
        let screenshotHeight = CGFloat(screenCapture.screenshotHeightInPixels)
        let displayWidth = CGFloat(screenCapture.displayWidthInPoints)
        let displayHeight = CGFloat(screenCapture.displayHeightInPoints)
        let displayFrame = screenCapture.displayFrame

        let clampedX = max(0, min(screenshotPixelX, screenshotWidth))
        let clampedY = max(0, min(screenshotPixelY, screenshotHeight))

        // Screenshot pixels → display points → bottom-left-origin globals.
        let displayLocalX = clampedX * (displayWidth / screenshotWidth)
        let displayLocalY = clampedY * (displayHeight / screenshotHeight)
        let appKitY = displayHeight - displayLocalY
        return CGPoint(
            x: displayLocalX + displayFrame.origin.x,
            y: appKitY + displayFrame.origin.y
        )
    }

    /// Moves the cursor to the location, then posts a left click
    /// (move → down → up) so the click lands where the model pointed.
    private func postMouseClick(at globalClickLocation: CGPoint) {
        let mouseEventSource = CGEventSource(stateID: .hidSystemState)
        let mouseMoveEvent = CGEvent(
            mouseEventSource: mouseEventSource,
            mouseType: .mouseMoved,
            mouseCursorPosition: globalClickLocation,
            mouseButton: .left
        )
        mouseMoveEvent?.post(tap: .cghidEventTap)
        let mouseDownEvent = CGEvent(
            mouseEventSource: mouseEventSource,
            mouseType: .leftMouseDown,
            mouseCursorPosition: globalClickLocation,
            mouseButton: .left
        )
        mouseDownEvent?.post(tap: .cghidEventTap)
        let mouseUpEvent = CGEvent(
            mouseEventSource: mouseEventSource,
            mouseType: .leftMouseUp,
            mouseCursorPosition: globalClickLocation,
            mouseButton: .left
        )
        mouseUpEvent?.post(tap: .cghidEventTap)
    }

    /// Types text at the current keyboard focus via the same unicode-string
    /// keystroke path dictation uses (Return/Tab by keycode, emoji-safe).
    private func postComputerUseTypedText(_ typedText: String) {
        let keyboardEventSource = CGEventSource(stateID: .hidSystemState)
        for typedCharacter in typedText {
            Self.postTypedCharacter(typedCharacter, keyboardEventSource: keyboardEventSource)
            Thread.sleep(forTimeInterval: 0.012)
        }
    }

    /// Key names the per-step prompt teaches → macOS virtual key codes.
    private static let computerUseKeyCodeByKeyNames: [String: CGKeyCode] = [
        "return": 36, "tab": 48, "escape": 53, "space": 49,
        "delete": 51, "forwarddelete": 117,
        "arrowup": 126, "arrowdown": 125, "arrowleft": 123, "arrowright": 124,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121
    ]

    /// Modifier names → macOS virtual key codes for hotkey combos.
    private static let computerUseModifierKeyCodes: [String: CGKeyCode] = [
        "cmd": 55, "command": 55, "shift": 56, "option": 58, "alt": 58, "control": 59, "ctrl": 59
    ]

    private func postComputerUseKeyPress(keyName: String) {
        guard let keyCode = Self.computerUseKeyCodeByKeyNames[keyName.lowercased()] else {
            print("⚠️ Computer-use key unknown: \(keyName)")
            return
        }
        let keyboardEventSource = CGEventSource(stateID: .hidSystemState)
        Self.postTypedKeyCode(keyCode, keyboardEventSource: keyboardEventSource)
    }

    /// Posts a modifier combo: each modifier down, the main key down/up,
    /// then modifiers up in reverse order. Modifier events are posted
    /// individually (the shared postTypedKeyCode helper always posts a
    /// down+up pair, which wouldn't hold a modifier across the main key).
    private func postComputerUseHotKey(keyNames: [String]) {
        guard let mainKeyName = keyNames.last,
              let mainKeyCode = Self.computerUseKeyCodeByKeyNames[mainKeyName]
                ?? Self.computerUseModifierKeyCodes[mainKeyName] else {
            print("⚠️ Computer-use hotkey has no valid main key: \(keyNames.joined(separator: "+"))")
            return
        }
        let modifierKeyCodes = keyNames.dropLast().compactMap { Self.computerUseModifierKeyCodes[$0] }
        let keyboardEventSource = CGEventSource(stateID: .hidSystemState)

        for modifierKeyCode in modifierKeyCodes {
            postComputerUseModifierKeyCode(modifierKeyCode, keyDown: true, keyboardEventSource: keyboardEventSource)
        }
        Self.postTypedKeyCode(mainKeyCode, keyboardEventSource: keyboardEventSource)
        for modifierKeyCode in modifierKeyCodes.reversed() {
            postComputerUseModifierKeyCode(modifierKeyCode, keyDown: false, keyboardEventSource: keyboardEventSource)
        }
    }

    private func postComputerUseModifierKeyCode(
        _ keyCode: CGKeyCode,
        keyDown: Bool,
        keyboardEventSource: CGEventSource?
    ) {
        let modifierKeyEvent = CGEvent(
            keyboardEventSource: keyboardEventSource,
            virtualKey: keyCode,
            keyDown: keyDown
        )
        modifierKeyEvent?.post(tap: .cghidEventTap)
    }

    private func postComputerUseScroll(deltaX: Int, deltaY: Int) {
        let scrollEventSource = CGEventSource(stateID: .hidSystemState)
        // wheel1 = vertical (negated so positive dy scrolls down per the
        // prompt contract); wheel2 = horizontal.
        guard let scrollEvent = CGEvent(
            scrollWheelEvent2Source: scrollEventSource,
            units: .pixel,
            wheelCount: 2,
            wheel1: Int32(-deltaY),
            wheel2: Int32(deltaX),
            wheel3: 0
        ) else { return }
        scrollEvent.post(tap: .cghidEventTap)
    }

}
