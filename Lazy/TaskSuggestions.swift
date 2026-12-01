//
//  TaskSuggestions.swift
//  Clicky
//
//  UI3 — morning task suggestions that hang under the notch. Once a day,
//  in the same morning window as the M3 batch (rule_daily on, after 6 am,
//  you're at the keyboard, no Focus, not paused), Clicky asks Claude for up
//  to three small jobs a background agent could do for you TODAY — grounded
//  only in what it can see here: recent email, the sticky board, overdue
//  routines. Each one hangs below the notch as a light card (time estimate,
//  outcome-first title, a blue ink note) with Do it / Adjust / Nah; hovering
//  shows its plan on a yellow pad. Do it starts a background agent (C8);
//  Adjust opens Home's chat with the job pre-filled so you can say what to
//  change; Nah bins it. Off switch: Home → Settings → "Suggest agent tasks".
//  The idea follows HeyClicky 1.1.7's proactive suggestions; the code, copy
//  and visuals are Clicky's own (rule 7).
//

import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Model

struct AgentTaskSuggestion: Codable, Identifiable, Equatable {
    let id: UUID
    let title: String
    let note: String
    let minutes: Int
    let plan: [String]
    let deliverable: String
    let goal: String
    let operatesScreen: Bool
    let source: String

    var sourceSymbol: String {
        switch source {
        case "mail": return "envelope.fill"
        case "todo": return "checklist"
        case "routine": return "clock.arrow.circlepath"
        default: return "sparkles"
        }
    }
}

// MARK: - Manager

@MainActor
final class TaskSuggestionsManager: ObservableObject {
    static let enabledDefaultsKey = "clickySuggestAgentTasks"
    private static let generatedDayDefaultsKey = "clickyTaskSuggestionsDay"
    private static let storedSuggestionsDefaultsKey = "clickyTaskSuggestions"
    private static let maximumSuggestionCount = 3

    @Published private(set) var suggestions: [AgentTaskSuggestion] = []
    /// False once the user hides the set with the header's ✕ (until the
    /// next morning's set, or a relaunch).
    @Published private(set) var isPresented = false
    @Published private(set) var isGenerating = false

    /// Builds the context block (mail, board, routines) the planner sees.
    var contextProvider: (() -> String)?
    var onDoIt: ((AgentTaskSuggestion) -> Void)?
    var onAdjust: ((AgentTaskSuggestion) -> Void)?

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool ?? true
    }

    init() {
        // Today's set survives a relaunch (an untouched card stays useful).
        let defaults = UserDefaults.standard
        if defaults.string(forKey: Self.generatedDayDefaultsKey) == Self.todayString,
           let storedData = defaults.data(forKey: Self.storedSuggestionsDefaultsKey),
           let stored = try? JSONDecoder().decode([AgentTaskSuggestion].self, from: storedData) {
            suggestions = stored
            isPresented = !stored.isEmpty
        }
    }

    /// Called by the proactive engine on every tick inside the morning
    /// window; generates at most once per day.
    func morningWindowOpened() {
        guard Self.isEnabled, !isGenerating,
              UserDefaults.standard.string(forKey: Self.generatedDayDefaultsKey) != Self.todayString else { return }
        Task { await generate() }
    }

    func doIt(_ suggestion: AgentTaskSuggestion) {
        remove(suggestion)
        onDoIt?(suggestion)
    }

    func adjust(_ suggestion: AgentTaskSuggestion) {
        remove(suggestion)
        onAdjust?(suggestion)
    }

    func nah(_ suggestion: AgentTaskSuggestion) {
        BrainLog.line("suggestions: nah — \(suggestion.title.prefix(80))")
        remove(suggestion)
    }

    func doAll() {
        let all = suggestions
        suggestions = []
        persist()
        all.forEach { onDoIt?($0) }
    }

    func nahToAll() {
        BrainLog.line("suggestions: nah to all (\(suggestions.count))")
        suggestions = []
        persist()
    }

    func hideForNow() {
        isPresented = false
    }

    private func remove(_ suggestion: AgentTaskSuggestion) {
        suggestions.removeAll { $0.id == suggestion.id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(suggestions) {
            UserDefaults.standard.set(data, forKey: Self.storedSuggestionsDefaultsKey)
        }
    }

    private static var todayString: String {
        ProactiveSuggestionEngine.dayString(Date())
    }

    // MARK: Generation

    private func generate() async {
        isGenerating = true
        defer { isGenerating = false }
        let context = contextProvider?() ?? ""
        // Marked before the call: a failed or empty day doesn't retry every
        // 60 s tick (that would spend credits all morning).
        UserDefaults.standard.set(Self.todayString, forKey: Self.generatedDayDefaultsKey)

        guard let generated = await TaskSuggestionPlanner.plan(context: context) else {
            BrainLog.line("suggestions: planner unavailable today")
            return
        }
        // Belt and braces: never offer a job the risk gate would stop
        // (sending, deleting beyond the Trash, buying).
        let safe = generated.filter { !RiskGate.isRiskyRunGoal($0.goal) }
            .prefix(Self.maximumSuggestionCount)
        BrainLog.line("suggestions: \(safe.count) task card(s) for today")
        guard !safe.isEmpty else { return }
        suggestions = Array(safe)
        persist()
        isPresented = true
        NSSound(named: "Tink")?.play()
    }
}

// MARK: - Planner (one Claude call a day)

enum TaskSuggestionPlanner {
    private static let systemPrompt = """
    you plan small jobs that a background agent on the user's mac can finish for them today. the agent can run shell commands (including curl for the web), run applescript, read and write files, and operate apps on screen. it cannot send email or messages, delete anything beyond the trash, or buy things — never propose those (drafts saved to a file or note are fine).

    the agent cannot open the user's email: their mail reaches you only through the summaries below. when a job needs an email, put everything the agent needs from it (sender, subject, what they asked) into the goal itself, and have drafts saved as a file on the desktop.

    propose at most 3 jobs, grounded ONLY in the context you are given — a real email, a real note or todo, a real overdue routine. never invent people, files, dates or facts. if nothing in the context is worth a job, return [].

    reply with ONLY a json array, no prose. each item:
    {"title": "outcome-first, under 60 chars, e.g. You'll have replies ready for Sam", "note": "one casual line under 40 chars on why", "minutes": estimated minutes as an integer, "plan": ["3 to 4 short steps"], "deliverable": "what they'll have at the end, under 40 chars", "goal": "the complete instruction for the agent, naming exactly what to read and where to save the result", "screen": true only if the job must click through an app on screen, "source": "mail" | "todo" | "routine" | "other"}
    """

    static func plan(context: String) async -> [AgentTaskSuggestion]? {
        let apiKey = ClaudeBrainTransport.loadAPIKey()
        guard !apiKey.isEmpty,
              !context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let endpointURL = URL(string: ClaudeBrainTransport.messagesEndpoint) else { return nil }

        let requestBody: [String: Any] = [
            "model": ClaudeBrainTransport.modelID(for: "smart"),
            "max_tokens": 4000,
            "output_config": ["effort": "low"],
            "system": systemPrompt,
            "messages": [["role": "user", "content": context]]
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: requestBody) else { return nil }
        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(ClaudeBrainTransport.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        request.httpBody = bodyData

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let contentBlocks = json["content"] as? [[String: Any]] else {
            return nil
        }
        let replyText = contentBlocks
            .filter { ($0["type"] as? String) == "text" }
            .compactMap { $0["text"] as? String }
            .joined()
        return parse(replyText)
    }

    /// Lenient: takes the outermost [...] in the reply and keeps every item
    /// that has a title and a goal.
    static func parse(_ replyText: String) -> [AgentTaskSuggestion] {
        guard let start = replyText.firstIndex(of: "["),
              let end = replyText.lastIndex(of: "]"), start < end,
              let arrayData = String(replyText[start...end]).data(using: .utf8),
              let items = (try? JSONSerialization.jsonObject(with: arrayData)) as? [[String: Any]] else {
            return []
        }
        return items.compactMap { item in
            guard let title = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
                  let goal = (item["goal"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !goal.isEmpty else {
                return nil
            }
            return AgentTaskSuggestion(
                id: UUID(),
                title: String(title.prefix(70)),
                note: String(((item["note"] as? String) ?? "").prefix(50)),
                minutes: (item["minutes"] as? Int) ?? Int((item["minutes"] as? Double) ?? 3),
                plan: ((item["plan"] as? [String]) ?? []).map { String($0.prefix(80)) },
                deliverable: String(((item["deliverable"] as? String) ?? "").prefix(50)),
                goal: goal,
                operatesScreen: (item["screen"] as? Bool) ?? false,
                source: (item["source"] as? String) ?? "other"
            )
        }
    }
}

// MARK: - Panel

/// Hangs the cards below the notch on the screen with the menu bar.
/// Visible while there are cards, the set isn't hidden, and Home is
/// closed (Home grows into that spot while open).
@MainActor
final class TaskSuggestionsPanelManager {
    static let horizontalMargin: CGFloat = 28
    static let cardSpacing: CGFloat = 16
    static let panelHeight: CGFloat = 600

    private let suggestionsManager: TaskSuggestionsManager
    private weak var notchChatManager: NotchChatManager?
    private var panel: NSPanel?
    private var cancellables: Set<AnyCancellable> = []

    init(suggestionsManager: TaskSuggestionsManager, notchChatManager: NotchChatManager) {
        self.suggestionsManager = suggestionsManager
        self.notchChatManager = notchChatManager
    }

    func startObserving() {
        guard cancellables.isEmpty else { return }
        suggestionsManager.$suggestions
            .combineLatest(suggestionsManager.$isPresented)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        notchChatManager?.$isHomeOpen
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
    }

    private func refresh() {
        let cardCount = suggestionsManager.suggestions.count
        let shouldShow = cardCount > 0
            && suggestionsManager.isPresented
            && !(notchChatManager?.isHomeOpen ?? false)
        guard shouldShow, let screen = NSScreen.screens.first ?? NSScreen.main else {
            panel?.orderOut(nil)
            return
        }
        let panel = ensurePanel()
        let visibleCards = CGFloat(min(cardCount, 3))
        let width = max(
            visibleCards * TaskSuggestionCard.width + (visibleCards - 1) * Self.cardSpacing,
            420
        ) + Self.horizontalMargin * 2
        let visibleFrame = screen.visibleFrame
        let frame = NSRect(
            x: screen.frame.midX - width / 2,
            y: visibleFrame.maxY - Self.panelHeight,
            width: width,
            height: Self.panelHeight
        )
        panel.setFrame(frame, display: true, animate: false)
        panel.orderFrontRegardless()
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let newPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: Self.panelHeight),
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
        let hostingView = NSHostingView(rootView: TaskSuggestionsBoardView(manager: suggestionsManager))
        hostingView.frame = newPanel.contentRect(forFrameRect: newPanel.frame)
        hostingView.autoresizingMask = [.width, .height]
        newPanel.contentView = hostingView
        panel = newPanel
        return newPanel
    }
}

private struct TaskSuggestionsBoardView: View {
    @ObservedObject var manager: TaskSuggestionsManager
    @State private var hoveredSuggestionID: UUID?

    private static let tilts: [Double] = [-2, 1.5, -1]

    private static let weekdayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE"
        return formatter
    }()

    private var headline: String {
        let count = manager.suggestions.count
        return count == 1 ? "1 thing I can take off your plate" : "\(count) things I can take off your plate"
    }

    var body: some View {
        VStack(spacing: 14) {
            SuggestionsHeaderTag(
                eyebrow: Self.weekdayFormatter.string(from: Date()),
                headline: headline,
                onClose: { manager.hideForNow() }
            )
            .pointerCursor()

            HStack(alignment: .top, spacing: TaskSuggestionsPanelManager.cardSpacing) {
                ForEach(Array(manager.suggestions.prefix(3).enumerated()), id: \.element.id) { index, suggestion in
                    VStack(spacing: 12) {
                        TaskSuggestionCard(
                            sourceSymbol: suggestion.sourceSymbol,
                            minutes: suggestion.minutes,
                            title: suggestion.title,
                            note: suggestion.note,
                            tiltDegrees: Self.tilts[index % Self.tilts.count],
                            isHighlighted: hoveredSuggestionID == suggestion.id,
                            onDoIt: { manager.doIt(suggestion) },
                            onAdjust: { manager.adjust(suggestion) },
                            onNah: { manager.nah(suggestion) }
                        )
                        .pointerCursor()
                        .onHover { isHovering in
                            withAnimation(.easeOut(duration: 0.15)) {
                                if isHovering {
                                    hoveredSuggestionID = suggestion.id
                                } else if hoveredSuggestionID == suggestion.id {
                                    hoveredSuggestionID = nil
                                }
                            }
                        }

                        if hoveredSuggestionID == suggestion.id, !suggestion.plan.isEmpty {
                            PlanPad(steps: suggestion.plan, deliverable: suggestion.deliverable)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                }
            }

            Spacer(minLength: 0)

            if manager.suggestions.count > 1 {
                HStack(spacing: 10) {
                    ClickyPillButton(title: "Nah to all", style: .darkSecondary) { manager.nahToAll() }
                    ClickyPillButton(title: "Do all \(manager.suggestions.count)", systemImage: "sparkles", style: .darkPrimary) {
                        manager.doAll()
                    }
                }
                .pointerCursor()
                .padding(6)
                .background(Capsule().fill(ClickyTheme.surface.opacity(0.9)))
                .padding(.bottom, 10)
            }
        }
        .padding(.top, 8)
        .padding(.horizontal, TaskSuggestionsPanelManager.horizontalMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}
