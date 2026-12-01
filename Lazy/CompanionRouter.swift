//
//  CompanionRouter.swift
//  Clicky
//
//  M14 — the learning loop's router (OpenJarvis capability 3).
//
//  OpenJarvis's Learning pillar is a cycle: classify the query, pick a model
//  BEFORE spending anything, record the outcome, recompute the policy from
//  history, route better next time. Clicky had the opposite: a static tier
//  setting plus a REACTIVE ladder — spend quota, hit a 429, then demote
//  (M7.3's lite-rescue rung exists only because the fast tier drained). This
//  file is the predictive half of that.
//
//  Three decisions, each visible at the call site:
//
//  1. Fast and Smart are NEVER touched. They are an explicit user choice and
//     behave byte-for-byte as before; only the opt-in "auto" tier is
//     router-controlled. (M14 locked decision.)
//  2. The heuristic is a COLD START, not the destination. Upstream's six rules
//     are ported so an empty install still routes sensibly; the learned
//     `query_class -> tier` map is what actually improves, and it needs
//     `min_samples` before it is allowed to overrule the heuristic.
//  3. Every false positive costs quota; a false negative costs an answer from
//     the weak model. So the classifier is biased TOWARD smart — a message
//     wrongly called "code" just means a better model answered, while a hard
//     question wrongly called "short" is the failure this project has already
//     paid for several times.
//
//  Upstream divergence, stated rather than hidden: HeuristicRewardFunction's
//  cost term is USD, and every Clicky turn costs exactly $0 — a constant term
//  would be dead weight in the formula. It is replaced by `cloudCalls`, the
//  scarce resource (free-tier quota) and the same axis M13 already chose to
//  carry cost, since cloud energy and cloud dollars are both unmeasurable from
//  this machine.
//
//  Cost on the hot path: one Set construction over the query plus a handful of
//  substring scans. No regex is compiled here — M12 removed the per-message
//  NSRegularExpression builds for exactly this reason.
//

import Foundation

enum CompanionRouter {

    // MARK: - Tunables (ported from upstream defaults)

    /// `TraceDrivenPolicy.min_samples` — below this the learned map never
    /// overrules the heuristic. Five is upstream's value.
    static let minimumLearnedSamples = 5

    /// `HeuristicRewardFunction` weights, upstream's own.
    private static let latencyWeight = 0.4
    private static let costWeight = 0.3
    private static let efficiencyWeight = 0.3

    /// Upstream normalises latency against 30 s (0 = 30s+, 1 = instant).
    private static let rewardMaxLatencySeconds = 30.0

    /// Upstream normalises cost against $0.01+. Clicky's cost axis is cloud
    /// calls: a 3-pass marker round is the most this app ever spends on one
    /// turn, so 3 is the denominator that makes the term mean something.
    private static let rewardMaxCloudCalls = 3.0

    // MARK: - Query classification

    /// Upstream's five categories, in upstream's evaluation order: content
    /// (code, math) wins over shape (short, long) because a 30-character
    /// "solve 2x+4" is a maths question, not a brief one.
    enum QueryClass: String, Codable, CaseIterable {
        case code
        case math
        case short
        case long
        case general

        var title: String { rawValue }
    }

    /// Classifies raw query text. Deterministic, allocation-light, no regex.
    static func classify(_ query: String) -> QueryClass {
        let text = query
        let lower = text.lowercased()
        let words = wordSet(lower)

        // Rule 1 — code. A fence alone is decisive. Otherwise require two
        // independent signals: single English words like "let", "class" and
        // "return" appear in ordinary prose ("let me know", "class starts"),
        // and one of them routing a greeting to the smart tier would quietly
        // spend the quota this feature exists to save.
        if lower.contains("```") || hasInlineCode(lower) || codeSyntaxMatches(lower) {
            return .code
        }
        if words.intersection(Self.codeKeywords).count >= 2 {
            return .code
        }

        // Rule 2 — maths. One hit is enough: the strong terms never appear in
        // casual chat, and over-triggering only costs the better model.
        if !words.intersection(Self.mathKeywords).isEmpty {
            return .math
        }

        // Rule 3 — short, before long (the two are mutually exclusive anyway;
        // the order matches upstream's rule table).
        let characterCount = text.count
        if characterCount < Self.shortQueryCharacterCount {
            return .short
        }
        if characterCount > Self.longQueryCharacterCount {
            return .long
        }

        // Rule 4 — a reasoning cue in a mid-length message is a request for
        // thought, which is what the smart tier buys.
        if !words.intersection(Self.reasoningKeywords).isEmpty {
            return .long
        }

        return .general
    }

    private static let shortQueryCharacterCount = 50
    private static let longQueryCharacterCount = 500

    /// Upstream's language keywords. Kept, but consumed as a set intersection
    /// with the two-signal rule above rather than as single-word tests.
    private static let codeKeywords: Set<String> = [
        "def", "class", "import", "function", "const", "var", "let",
        "return", "print", "void", "public", "static", "struct", "enum"
    ]

    /// Upstream's syntax patterns. Substring matches, so they survive
    /// tokenisation (`=>` and `->` contain no letters at all).
    private static let codeSyntaxPatternList: [String] = [
        "=>", "->", "if (", "for x in", "#include", "system.out",
        "console.log", "{ }", "()", "func ", "lambda "
    ]

    private static func codeSyntaxMatches(_ lower: String) -> Bool {
        for pattern in Self.codeSyntaxPatternList where lower.contains(pattern) {
            return true
        }
        return false
    }

    /// Single inline code — a backtick that actually wraps something. A lone
    /// stray tick in prose is not code, and the fence case already returned
    /// before this is reached.
    private static func hasInlineCode(_ lower: String) -> Bool {
        let ticks = lower.filter { $0 == "`" }
        guard ticks.count >= 2 else { return false }
        // Two or more ticks in the same message: treat as inline code unless
        // they are the fence this function is not responsible for.
        return !lower.contains("```")
    }

    /// Upstream's maths terms. "sum" and "limit" are ordinary English, but a
    /// false positive here only selects the better model.
    private static let mathKeywords: Set<String> = [
        "solve", "integral", "equation", "proof", "derivative", "matrix",
        "calculate", "compute", "sigma", "sum", "limit", "probability"
    ]

    /// Upstream's rule-4 reasoning cues.
    private static let reasoningKeywords: Set<String> = [
        "explain", "analyze", "analyse", "compare", "comparison",
        "step-by-step", "describe", "summarize", "summarise", "reasoning",
        "pros", "cons", "trade-off", "tradeoff"
    ]

    /// Splits on anything that is not a letter, digit or underscore — the
    /// explicit `\b` semantics M12 wrote out for the skill matcher, reused so
    /// "let" never matches "letter" and "sum" never matches "summary".
    private static func wordSet(_ lower: String) -> Set<String> {
        var words = Set<String>()
        var current = ""
        for character in lower {
            if character.isLetter || character.isNumber || character == "_" {
                current.append(character)
            } else if !current.isEmpty {
                words.insert(current)
                current = ""
            }
        }
        if !current.isEmpty { words.insert(current) }
        return words
    }

    // MARK: - Decision

    struct Decision: Equatable {
        /// Always a real tier: "fast" or "smart". "auto" never escapes here.
        let tier: String
        let queryClass: QueryClass
        /// Plain words for the `route:` evidence line — a routing decision
        /// with no stated reason is exactly the silent behaviour M7.7 was
        /// built to eliminate.
        let reason: String
        /// True when the learned map, not the heuristic, chose the tier.
        let learned: Bool
    }

    /// The hot-path entry. `setting` is the user's tier preference already
    /// reduced by the persona override (Pip collapses to "fast" upstream of
    /// here); "auto" is the only value this function is allowed to change.
    static func decide(query: String, setting: String, isRun: Bool) -> Decision {
        guard setting == "auto" else {
            // Locked invariant: an explicit choice is honoured verbatim.
            return Decision(
                tier: setting == "smart" ? "smart" : "fast",
                queryClass: classify(query),
                reason: "setting=\(setting)",
                learned: false
            )
        }

        let queryClass = classify(query)

        // Rule 0 — an agent or GUI run never downgrades. Runs are the turns
        // that must not fail (30 tool calls / 300 s of work already committed),
        // and upstream groups its own RouteStats by `agent`, so routing by run
        // kind is sanctioned rather than invented. This also means the heuristic
        // cannot send a short goal like "create a folder" to the weak model.
        if isRun {
            return Decision(
                tier: "smart",
                queryClass: queryClass,
                reason: "auto · agent run",
                learned: false
            )
        }

        // Learned layer first — but only once it has the samples to be trusted.
        if let learned = preferredTier(for: queryClass) {
            return Decision(
                tier: learned.tier,
                queryClass: queryClass,
                reason: "auto · learned \(queryClass.rawValue) (\(learned.samples) samples)",
                learned: true
            )
        }

        return Decision(
            tier: heuristicTier(for: queryClass),
            queryClass: queryClass,
            reason: "auto · heuristic \(queryClass.rawValue)",
            learned: false
        )
    }

    /// Upstream's six priority rules, mapped onto Clicky's two real tiers.
    /// Rule 5 (urgency → smallest) is intentionally absent: Clicky's instant
    /// local pre-route already answers one-step commands before the brain is
    /// ever called, so by the time a query reaches this function urgency has
    /// been handled or it was never a latency problem.
    static func heuristicTier(for queryClass: QueryClass) -> String {
        switch queryClass {
        case .code, .math, .long:
            return "smart"
        case .short, .general:
            return "fast"
        }
    }

    // MARK: - Learned policy (TraceDrivenPolicy)

    struct TierVote: Codable, Equatable {
        let tier: String
        let samples: Int
        /// 0.6 · success rate + 0.4 · mean reward, upstream's composite.
        let composite: Double
    }

    struct Policy: Codable, Equatable {
        var minimumSamples: Int = CompanionRouter.minimumLearnedSamples
        var updatedAt: Date?
        /// `QueryClass.rawValue` → the best-scoring tier for that class.
        var tiersByClass: [String: TierVote] = [:]

        var isEmpty: Bool { tiersByClass.isEmpty }
    }

    private static var cachedPolicy: Policy?
    private static var policyLoaded = false

    /// The learned map, loaded once per process and then held in memory —
    /// reading the file on every turn would put disk I/O on the path M13
    /// measured down to two syscalls.
    static func policy() -> Policy {
        if !policyLoaded {
            policyLoaded = true
            cachedPolicy = Self.readPolicyFile() ?? Policy()
        }
        return cachedPolicy ?? Policy()
    }

    /// Recomputes `query_class → tier` from every stored trace and persists
    /// it. Called when the Efficiency page appears — deliberately OFF the hot
    /// path, so learning costs a turn nothing. The in-memory copy updates
    /// immediately, which is what makes the loop demonstrable: visit Settings,
    /// and the next Auto turn routes by the new policy.
    @discardableResult
    static func refreshPolicy() -> Policy {
        let traces = EfficiencyLedger.loadTraces()
        guard !traces.isEmpty else {
            let empty = Policy()
            cachedPolicy = empty
            policyLoaded = true
            return empty
        }

        // class → tier → (successes, reward total, count)
        var tally: [String: [String: (successes: Int, reward: Double, count: Int)]] = [:]
        for trace in traces where trace.queryClass != nil {
            guard let className = trace.queryClass else { continue }
            let tier = Self.tierKey(forModel: trace.model)
            var byTier = tally[className] ?? [:]
            var entry = byTier[tier] ?? (successes: 0, reward: 0, count: 0)
            entry.count += 1
            if trace.succeeded { entry.successes += 1 }
            if let reward = trace.reward { entry.reward += reward }
            byTier[tier] = entry
            tally[className] = byTier
        }

        var updated = Policy()
        updated.updatedAt = Date()
        for (className, byTier) in tally {
            var best: TierVote?
            for (tier, entry) in byTier where entry.count >= updated.minimumSamples {
                let successRate = Double(entry.successes) / Double(entry.count)
                let meanReward = entry.reward / Double(entry.count)
                // Upstream's composite: 60% outcome, 40% feedback. Clicky's
                // `reward` stands in for feedback until the judge (Stage C)
                // supplies a real one, and `refreshPolicy` scores the mean of
                // whatever is recorded rather than assuming it exists.
                let score = 0.6 * successRate + 0.4 * meanReward
                if best == nil || score > best!.composite {
                    best = TierVote(tier: tier, samples: entry.count, composite: score)
                }
            }
            if let best { updated.tiersByClass[className] = best }
        }

        cachedPolicy = updated
        policyLoaded = true
        Self.writePolicyFile(updated)

        BrainLog.line(
            "learn: policy refreshed from \(traces.count) trace(s) — "
                + "\(updated.tiersByClass.count) class(es) reached \(updated.minimumSamples) samples"
                + (updated.tiersByClass.isEmpty ? " (heuristic still in charge)" : "")
        )
        return updated
    }

    /// Only fires when the class has enough samples (checked in
    /// `refreshPolicy`), so a thin class can never overrule the heuristic.
    static func preferredTier(for queryClass: QueryClass) -> TierVote? {
        policy().tiersByClass[queryClass.rawValue]
    }

    /// Traces record the model ID, not the tier. Map back so one tier's
    /// ladder rungs all count as the same decision the router made: the C4
    /// Claude IDs first (haiku-5-5 = fast, sonnet-5-5/opus = smart — a
    /// sonnet demoted to haiku on 429 lands in fast, which is where it
    /// actually ran), then the Gemini IDs the pre-C3 traces in
    /// `traces.jsonl` still carry, so old and new traces group side by side.
    private static func tierKey(forModel model: String) -> String {
        if model.contains("sonnet") || model.contains("opus") || model.contains("3.8") {
            return "smart"
        }
        if model.contains("haiku") || model.contains("3.6") || model.contains("3.5") {
            return "fast"
        }
        // Serve bridge / Ollama / anything unrecognised: the semantic choice
        // they were invoked under is not recoverable from the ID alone, so
        // file them under fast (the default tier) rather than inventing smart.
        return "fast"
    }

    // MARK: - Reward (HeuristicRewardFunction port)

    /// `0.4·latency + 0.3·cost + 0.3·efficiency` in [0, 1].
    ///
    /// Efficiency needs prompt+completion totals; Claude's native stream
    /// and Ollama always report both, but the serve bridge records none
    /// (M13: the request body never asks — `stream_options` is not
    /// universally supported and a 400 there would break every turn). When
    /// either total is unknown the remaining two factors are RENORMALISED
    /// over their own weights instead of being guessed — an invented
    /// efficiency term would poison the very signal the learned policy
    /// scores on.
    static func reward(
        totalMilliseconds: Int,
        cloudCalls: Int,
        promptTokens: Int?,
        completionTokens: Int?
    ) -> Double {
        let latency = 1 - min(1, max(0, Double(totalMilliseconds) / 1000 / Self.rewardMaxLatencySeconds))
        let cost = 1 - min(1, max(0, Double(cloudCalls) / Self.rewardMaxCloudCalls))

        if let promptTokens, let completionTokens, promptTokens + completionTokens > 0 {
            let efficiency = Double(completionTokens) / Double(promptTokens + completionTokens)
            return clamp01(
                Self.latencyWeight * latency
                    + Self.costWeight * cost
                    + Self.efficiencyWeight * efficiency
            )
        }
        return clamp01(
            (Self.latencyWeight * latency + Self.costWeight * cost)
                / (Self.latencyWeight + Self.costWeight)
        )
    }

    private static func clamp01(_ value: Double) -> Double {
        min(1, max(0, value))
    }

    // MARK: - Policy persistence

    private static var policyFileURL: URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("com.yourcompany.leanring-buddy", isDirectory: true)
            .appendingPathComponent("routing-policy.json")
    }

    private static func readPolicyFile() -> Policy? {
        guard let url = Self.policyFileURL,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Policy.self, from: data)
    }

    private static func writePolicyFile(_ policy: Policy) {
        guard let url = Self.policyFileURL,
              let data = try? JSONEncoder().encode(policy) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Persists a policy written by somebody else — `SpecSearch` applies a
    /// gated `auto`-tier edit by replacing the whole policy, then the next
    /// `refreshPolicy()` recomputes from traces on top of it. Internal (M2
    /// access rule) so the applier can reach it.
    static func storePolicy(_ policy: Policy) {
        cachedPolicy = policy
        policyLoaded = true
        writePolicyFile(policy)
    }
}
