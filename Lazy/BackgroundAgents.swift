//
//  BackgroundAgents.swift
//  Clicky
//
//  C8 — background agents. [AGENT:] / [GUI:] runs no longer hold the turn:
//  each one becomes a `BackgroundAgentRun` the manager schedules, the user
//  keeps talking, and the outcome is delivered when it lands (HUD card +
//  sound, typed transcript entry, spoken outcome when the companion is
//  idle). The functional idea follows HeyClicky's background agents; the
//  code, copy and sounds are Clicky's own (macOS system sounds, no shipped
//  HeyClicky assets — rule 7).
//
//  Scheduling rule: shell/file runs execute in parallel (up to 3); runs that
//  operate the screen ([GUI:] goals) execute one at a time, because they
//  share the mouse, the keyboard focus and the per-step AX badge index.
//

import AppKit
import Combine
import Foundation

/// One background run, observed by its HUD card.
@MainActor
final class BackgroundAgentRun: ObservableObject, Identifiable {
    enum Status: Equatable {
        case queued
        case running
        /// Paused on an ask_user question until the user answers.
        case waitingForUser
        case succeeded
        case failed
        case stopped

        var isFinished: Bool {
            switch self {
            case .queued, .running, .waitingForUser: return false
            case .succeeded, .failed, .stopped: return true
            }
        }
    }

    let id = UUID()
    let goal: String
    /// The brain's few-word plan line ("on it.") — kept for the transcript.
    let planText: String
    /// [GUI:] goals operate the screen and are serialized.
    let operatesScreen: Bool
    let source: ReplySource
    /// Conversation the run was launched from (its outcome lands there).
    let conversationID: UUID?
    let createdAt = Date()

    @Published fileprivate(set) var status: Status = .queued
    @Published fileprivate(set) var startedAt: Date?
    @Published fileprivate(set) var finishedAt: Date?
    @Published fileprivate(set) var latestStepLine = ""
    @Published fileprivate(set) var stepCount = 0
    @Published fileprivate(set) var outcomeLine = ""
    /// The question the run is waiting on (status `.waitingForUser`).
    @Published fileprivate(set) var pendingQuestion: String?
    fileprivate var questionAskedAt: Date?

    fileprivate var task: Task<Void, Never>?
    fileprivate var answerContinuation: CheckedContinuation<String, Never>?

    /// Running or paused on a question — either way it holds its slot.
    var holdsSlot: Bool { status == .running || status == .waitingForUser }

    init(goal: String, planText: String, operatesScreen: Bool, source: ReplySource, conversationID: UUID?) {
        self.goal = goal
        self.planText = planText
        self.operatesScreen = operatesScreen
        self.source = source
        self.conversationID = conversationID
    }

    /// Short card title: the goal's first clause, capitalized.
    var title: String {
        let trimmedGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstClause = trimmedGoal.split(separator: ",", maxSplits: 1).first.map(String.init) ?? trimmedGoal
        let capped = firstClause.count > 60 ? String(firstClause.prefix(57)) + "…" : firstClause
        return capped.prefix(1).uppercased() + capped.dropFirst()
    }
}

@MainActor
final class BackgroundAgentManager: ObservableObject {
    static let maximumConcurrentShellRuns = 3
    /// Finished cards stay visible this long unless dismissed first.
    static let finishedCardLifetimeInSeconds: TimeInterval = 90

    @Published private(set) var runs: [BackgroundAgentRun] = []

    /// Executes one run's work (CompanionManager.executeAgentRun) and returns
    /// its outcome. Progress lines arrive through `noteProgress`.
    var executeRun: ((BackgroundAgentRun) async -> AgentRunOutcome)?
    /// Called once per run when it reaches a finished status.
    var onRunFinished: ((BackgroundAgentRun) -> Void)?
    /// Called whenever the number of queued/running runs changes.
    var onActiveRunCountChanged: ((Int) -> Void)?
    /// Called when a run pauses on a question for the user.
    var onRunNeedsInput: ((BackgroundAgentRun) -> Void)?

    /// How long a question waits for an answer before the agent is told to
    /// carry on without one.
    static let answerTimeoutInSeconds: TimeInterval = 180

    var activeRuns: [BackgroundAgentRun] {
        runs.filter { !$0.status.isFinished }
    }

    @discardableResult
    func launch(
        goal: String,
        planText: String,
        operatesScreen: Bool,
        source: ReplySource,
        conversationID: UUID?
    ) -> BackgroundAgentRun {
        let run = BackgroundAgentRun(
            goal: goal,
            planText: planText,
            operatesScreen: operatesScreen,
            source: source,
            conversationID: conversationID
        )
        runs.append(run)
        BrainLog.line("agents: queued \(run.id.uuidString.prefix(8)) (\(operatesScreen ? "screen" : "shell")) — \(String(goal.prefix(120)))")
        NSSound(named: "Pop")?.play()
        startEligibleRuns()
        reportActiveCount()
        return run
    }

    /// Stops one run: a queued run never starts; a running one is cancelled
    /// (the tool loop stops at its next boundary and the serve fallback
    /// interrupts server-side).
    func stop(_ run: BackgroundAgentRun) {
        switch run.status {
        case .queued:
            finish(run, status: .stopped, outcomeLine: "Stopped before it started.")
        case .running:
            run.task?.cancel()
        case .waitingForUser:
            run.task?.cancel()
            resumeQuestion(of: run, with: "(the user stopped this task — stop now)")
        case .succeeded, .failed, .stopped:
            break
        }
    }

    // MARK: - Questions (ask_user)

    /// Oldest run paused on a question — the one the user's next message
    /// answers.
    var oldestWaitingRun: BackgroundAgentRun? {
        runs
            .filter { $0.status == .waitingForUser }
            .min { ($0.questionAskedAt ?? .distantFuture) < ($1.questionAskedAt ?? .distantFuture) }
    }

    /// Pauses a run on a question and suspends until the user answers, the
    /// timeout passes, or the run is stopped. Returns the text handed back to
    /// the agent as the tool result.
    func waitForAnswer(runID: UUID, question: String) async -> String {
        guard let run = runs.first(where: { $0.id == runID }), run.status == .running else {
            return "(the user can't be asked right now — choose the safest sensible option, or stop and explain what you need)"
        }
        run.status = .waitingForUser
        run.pendingQuestion = question
        run.questionAskedAt = Date()
        BrainLog.line("agents: \(run.id.uuidString.prefix(8)) needs you — \(String(question.prefix(140)))")
        NSSound(named: "Ping")?.play()
        onRunNeedsInput?(run)

        let timeoutTask = Task { [weak self, weak run] in
            try? await Task.sleep(nanoseconds: UInt64(Self.answerTimeoutInSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self, let run else { return }
            BrainLog.line("agents: \(run.id.uuidString.prefix(8)) question timed out")
            self.resumeQuestion(
                of: run,
                with: "(the user didn't answer within \(Int(Self.answerTimeoutInSeconds / 60)) minutes — choose the safest sensible option, or stop and explain exactly what you need)"
            )
        }
        let answer = await withCheckedContinuation { continuation in
            run.answerContinuation = continuation
        }
        timeoutTask.cancel()
        return answer
    }

    /// Delivers the user's answer to the oldest waiting run. Returns that
    /// run, or nil when no run is waiting.
    @discardableResult
    func answerOldestWaitingRun(_ answer: String) -> BackgroundAgentRun? {
        guard let run = oldestWaitingRun else { return nil }
        BrainLog.line("agents: \(run.id.uuidString.prefix(8)) got its answer")
        resumeQuestion(of: run, with: "The user answered: \(answer)")
        return run
    }

    private func resumeQuestion(of run: BackgroundAgentRun, with toolResultText: String) {
        guard let continuation = run.answerContinuation else { return }
        run.answerContinuation = nil
        run.pendingQuestion = nil
        run.questionAskedAt = nil
        if run.status == .waitingForUser {
            run.status = .running
        }
        continuation.resume(returning: toolResultText)
    }

    func stopAll() {
        for run in activeRuns {
            stop(run)
        }
    }

    func dismiss(_ run: BackgroundAgentRun) {
        guard run.status.isFinished else { return }
        runs.removeAll { $0.id == run.id }
    }

    /// Records one tool-progress line for a run (shown on its card).
    func noteProgress(_ progressLine: String, for runID: UUID) {
        guard let run = runs.first(where: { $0.id == runID }) else { return }
        run.stepCount += 1
        run.latestStepLine = progressLine
    }

    // MARK: - Scheduling

    private func startEligibleRuns() {
        var runningShellCount = runs.filter { $0.holdsSlot && !$0.operatesScreen }.count
        var isScreenBusy = runs.contains { $0.holdsSlot && $0.operatesScreen }

        for run in runs where run.status == .queued {
            if run.operatesScreen {
                guard !isScreenBusy else { continue }
                isScreenBusy = true
            } else {
                guard runningShellCount < Self.maximumConcurrentShellRuns else { continue }
                runningShellCount += 1
            }
            start(run)
        }
    }

    private func start(_ run: BackgroundAgentRun) {
        guard let executeRun else {
            finish(run, status: .failed, outcomeLine: "The agent runner isn't available.")
            return
        }
        run.status = .running
        run.startedAt = Date()
        BrainLog.line("agents: started \(run.id.uuidString.prefix(8))")
        run.task = Task { [weak self, weak run] in
            guard let run else { return }
            let outcome = await executeRun(run)
            guard let self else { return }
            let outcomeLine = CompanionManager.agentRunOutcomeLine(outcome)
            if outcome.failureDescription != nil {
                self.finish(run, status: .failed, outcomeLine: outcomeLine)
            } else if outcome.didStopEarly, outcome.earlyStopReason == "cancelled" {
                self.finish(run, status: .stopped, outcomeLine: "Stopped.")
            } else {
                self.finish(run, status: .succeeded, outcomeLine: outcomeLine)
            }
        }
    }

    private func finish(_ run: BackgroundAgentRun, status: BackgroundAgentRun.Status, outcomeLine: String) {
        guard !run.status.isFinished else { return }
        resumeQuestion(of: run, with: "(the task ended)")
        run.status = status
        run.finishedAt = Date()
        run.outcomeLine = outcomeLine
        run.task = nil
        let elapsed = run.startedAt.map { Date().timeIntervalSince($0) } ?? 0
        BrainLog.line(String(
            format: "agents: %@ %@ after %.1fs, %d step(s) — %@",
            String(describing: status),
            String(run.id.uuidString.prefix(8)),
            elapsed,
            run.stepCount,
            String(outcomeLine.prefix(160))
        ))
        switch status {
        case .succeeded: NSSound(named: "Glass")?.play()
        case .failed: NSSound(named: "Basso")?.play()
        case .stopped, .queued, .running, .waitingForUser: break
        }
        onRunFinished?(run)
        scheduleAutoDismiss(run)
        startEligibleRuns()
        reportActiveCount()
    }

    private func scheduleAutoDismiss(_ run: BackgroundAgentRun) {
        let runID = run.id
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.finishedCardLifetimeInSeconds * 1_000_000_000))
            self?.runs.removeAll { $0.id == runID && $0.status.isFinished }
        }
    }

    private func reportActiveCount() {
        onActiveRunCountChanged?(activeRuns.count)
    }
}
