//
//  TraceJudge.swift
//  Clicky
//
//  M14 Stage C — the quality signal M13 deliberately deferred to this
//  milestone.
//
//  M13 measures COST: time, tokens, CPU, joules, cloud calls. It cannot say
//  which of two replies was better, because that needs somebody to READ the
//  reply. This is that somebody — the missing 40% of the composite the
//  learned router scores on (`0.6 · outcome + 0.4 · feedback`).
//
//  Four constraints shape it, each a rule this project already holds:
//
//  1. STRICT $0 / exactly two credentials — the judge is one Claude
//     call, reusing the key already installed. No new account, no paid tier.
//  2. NEVER ON THE TURN PATH — judging runs from Settings, explicitly, on
//     turns already finished. A healthy chat turn pays nothing for this.
//  3. THE JUDGE MUST NOT BE THE JUDGE'S OWN SUBJECT — the SMART tier
//     (claude-sonnet-5-5) scores replies, and the fast tier is what usually
//     produced them. Same-vendor bias is not eliminated by this, only
//     reduced; the Efficiency card says so rather than implying independence.
//  4. NO SELF-RECURSION — judge turns are recorded with route `learn`, and
//     `learn` traces are excluded from sampling and from the routing policy.
//     Without that, scoring turns would generate turns to score forever.
//
//  Sampling is bounded by a per-day budget (default 3) and only considers
//  turns that actually carry both excerpts: a failed turn has no reply to
//  read, and its `succeeded = false` already feeds the success-rate term.
//

import Foundation

enum TraceJudge {

    // MARK: - Budget

    /// Upstream's feedback collector is unbounded; Clicky's free tier is not.
    /// Three verdicts a day is enough for the composite to move over a week
    /// without ever competing with a chat turn for quota.
    static let dailyJudgmentBudget = 3

    private static let budgetDateKey = "clickyJudgeLastBudgetDay"
    private static let budgetUsedKey = "clickyJudgeUsedToday"

    private static var budgetDay: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = .current
        return formatter.string(from: Date())
    }

    /// Resets the counter automatically when the calendar day rolls over —
    /// the same equality-as-daily-retry pattern the TTS quota lock uses.
    private static func consumedToday() -> Int {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: budgetDateKey) == budgetDay else { return 0 }
        return defaults.integer(forKey: budgetUsedKey)
    }

    private static func noteConsumed() {
        let defaults = UserDefaults.standard
        defaults.set(budgetDay, forKey: budgetDateKey)
        defaults.set(consumedToday() + 1, forKey: budgetUsedKey)
    }

    // MARK: - Sampling

    /// Newest-first, unjudged, judgeable, and never a `learn` turn (see the
    /// recursion note in the header).
    static func candidates(limit: Int) -> [EfficiencyLedger.Trace] {
        let remaining = max(0, dailyJudgmentBudget - consumedToday())
        guard remaining > 0 else { return [] }

        // `loadTraces()` already joins feedback.jsonl, so a non-nil score
        // means this turn has been judged — no second file read needed.
        return EfficiencyLedger.loadTraces()
            .filter { trace in
                guard !trace.route.hasPrefix("learn") else { return false }
                guard trace.replyExcerpt?.isEmpty == false else { return false }
                guard trace.queryExcerpt?.isEmpty == false else { return false }
                guard !trace.id.isEmpty, trace.feedback == nil else { return false }
                return true
            }
            .sorted { $0.timestamp > $1.timestamp }
            .prefix(min(limit, remaining))
            .map { $0 }
    }

    // MARK: - One verdict

    struct Verdict {
        let score: Double
        let note: String
    }

    static func judge(_ trace: EfficiencyLedger.Trace) async -> Verdict? {
        let apiKey = ClaudeBrainTransport.loadAPIKey()
        guard !apiKey.isEmpty else {
            BrainLog.line("learn: judge skipped — no Claude key")
            return nil
        }
        guard let url = URL(string: ClaudeBrainTransport.messagesEndpoint) else { return nil }

        // The SMART tier grades, so a fast-tier reply is judged by a stronger
        // model than the one that wrote it.
        let judgeModelID = ClaudeBrainTransport.modelID(for: "smart")

        let question = trace.queryExcerpt ?? ""
        let answer = trace.replyExcerpt ?? ""
        let prompt = """
        You are grading one answer an assistant gave. Score how USEFUL and \
        CORRECT it looks on a 0.0-1.0 scale.

        Be strict but fair: 0.9+ = directly answers, no errors, no filler. \
        0.6-0.8 = answers but with a gap, hedging or padding. 0.3-0.5 = partial, \
        evasive or visibly wrong. below 0.3 = failed to answer or invented \
        something. Do NOT reward length. Do NOT penalise a short honest \
        "i couldn't verify that" — that is the correct behaviour when the \
        question cannot be answered.

        Reply with EXACTLY two lines:
        SCORE: <number>
        NOTE: <one short sentence>

        The question:
        \(question)

        The answer:
        \(answer)
        """

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(ClaudeBrainTransport.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "model": judgeModelID,
            "max_tokens": 120,
            "temperature": 0,
            "messages": [
                ["role": "user", "content": prompt]
            ]
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                BrainLog.line("learn: judge call failed (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0))")
                return nil
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let blocks = json["content"] as? [[String: Any]]
            else { return nil }
            // Claude's Messages API returns content blocks, not a bare string.
            let content = blocks
                .filter { ($0["type"] as? String) == "text" }
                .compactMap { $0["text"] as? String }
                .joined(separator: "\n")

            guard let verdict = parseVerdict(content) else {
                BrainLog.line("learn: judge reply had no score — ignored rather than guessed")
                return nil
            }
            return verdict
        } catch {
            if Task.isCancelled { return nil }
            BrainLog.line("learn: judge call threw (\(error.localizedDescription))")
            return nil
        }
    }

    /// Two-line format, parsed defensively: a model that adds a preamble must
    /// not become a fabricated score. No number in range = no verdict, and no
    /// verdict is always better than an invented one.
    static func parseVerdict(_ content: String) -> Verdict? {
        var score: Double?
        var note = ""

        for rawLine in content.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let upper = line.uppercased()
            if upper.hasPrefix("SCORE:") {
                let digits = line.dropFirst("SCORE:".count)
                    .trimmingCharacters(in: .whitespaces)
                if let value = Double(digits), value >= 0, value <= 1 {
                    score = value
                }
            } else if upper.hasPrefix("NOTE:") {
                note = line.dropFirst("NOTE:".count).trimmingCharacters(in: .whitespaces)
            }
        }

        // Fall back to the first 0..1 number anywhere — some models write
        // "SCORE: 0.85/1.0" or bold the figure. Scanned by splitting on
        // non-numeric characters rather than a regular expression: this runs
        // at most three times a day, but M12 removed per-call regex
        // compilation for stalls and it costs nothing to stay consistent.
        if score == nil {
            let pieces = content.split {
                !($0.isNumber || $0 == ".")
            }
            for piece in pieces {
                guard let value = Double(piece), value >= 0, value <= 1 else { continue }
                score = value
                break
            }
        }

        guard let score else { return nil }
        if note.isEmpty { note = "scored without a note" }
        return Verdict(score: score, note: String(note.prefix(200)))
    }

    // MARK: - Entry point

    /// Runs up to the remaining daily budget. Off the turn path by
    /// construction: the only caller is the Settings page.
    @discardableResult
    static func judgeSampledTurns() async -> Int {
        let pending = candidates(limit: dailyJudgmentBudget)
        guard !pending.isEmpty else { return 0 }

        var judged = 0
        for trace in pending {
            guard !Task.isCancelled else { break }
            if let verdict = await judge(trace) {
                EfficiencyLedger.recordFeedback(
                    traceID: trace.id,
                    score: verdict.score,
                    judge: ClaudeBrainTransport.modelID(for: "smart"),
                    note: verdict.note
                )
                noteConsumed()
                judged += 1
                BrainLog.line(
                    "learn: judged \(trace.route) · \(trace.model) "
                        + "class=\(trace.queryClass ?? "?") score=\(String(format: "%.2f", verdict.score)) "
                        + "— \(verdict.note)"
                )
            }
        }
        return judged
    }
}
