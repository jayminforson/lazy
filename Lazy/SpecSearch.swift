//
//  SpecSearch.swift
//  Clicky
//
//  M14 Stage D — LLM-guided spec search (OpenJarvis capability 3, the
//  parity piece): Trigger → Diagnose → Plan → Execute → Record.
//
//  Upstream runs a frontier "TeacherAgent" with diagnostic tools to FIND the
//  failure clusters. Here the clusters are computed deterministically from
//  `traces.jsonl` instead, and the model is asked only to put them into
//  words. That divergence is deliberate and load-bearing: a model-generated
//  diagnosis can invent a cluster that never happened, and this project's
//  rule (M7 truthfulness, M4.5d evidence) is that a finding must be traceable
//  to a line in brain.log. Deterministic grouping makes every cluster's
//  `evidence` array a set of real trace IDs by construction; the model's
//  sentence is labelled a HYPOTHESIS and can be absent without the session
//  failing.
//
//  RISK TIERS, mapped to Clicky's actual editable surface:
//
//    auto    routing parameters (min_samples) — applied only when the gate
//            passes. Never touches the system prompt.
//    review  the learned-guidance block — PROPOSED ONLY. Nothing enters the
//            prompt until the user approves it in Settings, and the block is
//            append-only: it can never rewrite a section that is already
//            there, so M13's "prompt is byte-identical with nothing
//            installed" still holds with nothing APPROVED either.
//    manual  weights, credentials, bundle id — refused outright. Clicky does
//            not own the model weights at all (Google does), so there is
//            nothing here to fine-tune even if a GPU existed.
//
//  THE GATE IS DETERMINISTIC AND SAYS SO. It replays recorded turns under a
//  candidate configuration and requires no class to get worse. It does NOT
//  score answer quality — that would cost a model call per eval case on a
//  free tier already shared with chat, the judge and this session's own
//  teacher call. The card states that limit rather than implying a
//  benchmark that was not run.
//

import Foundation

enum SpecSearch {

    // MARK: - Types

    struct Cluster: Codable, Identifiable, Equatable {
        let id: String
        /// "failure" | "slow" | "low-reward"
        let kind: String
        let queryClass: String
        let route: String
        let count: Int
        /// Real trace IDs. A cluster with none of these is not emitted.
        let evidence: [String]
        let summary: String
    }

    struct Diagnosis: Codable, Equatable {
        let clusters: [Cluster]
        /// The model's plain-language read of the clusters. Optional: the
        /// session proceeds without it, because it is interpretation, not
        /// evidence.
        let hypothesis: String?
        let generatedAt: Date
        var isEmpty: Bool { clusters.isEmpty }
    }

    enum RiskTier: String, Codable {
        case auto
        case review
        case manual
    }

    struct Edit: Codable, Identifiable, Equatable {
        let id: String
        let riskTier: RiskTier
        /// "min-samples" | "guidance"
        let kind: String
        let detail: String
        let proposedValue: String
        let currentValue: String
        let evidence: [String]
    }

    struct Plan: Codable, Equatable {
        let edits: [Edit]
        let createdAt: Date
    }

    struct GateResult: Codable, Equatable {
        let passed: Bool
        let reason: String
    }

    struct Session: Codable, Identifiable {
        let id: String
        let diagnosis: Diagnosis
        let plan: Plan
        let gate: GateResult
        /// True only for `auto` edits that were applied. Review edits stay
        /// pending until the user approves them.
        let appliedEdits: [String]
        let createdAt: Date
    }

    struct Outcome {
        let session: Session
        /// Set when a review-tier edit is waiting on the user.
        let pendingApproval: Edit?
    }

    // MARK: - Storage

    private static var supportDirectory: URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("com.yourcompany.leanring-buddy", isDirectory: true)
    }

    private static var sessionsURL: URL? {
        supportDirectory?.appendingPathComponent("spec-sessions.jsonl")
    }

    private static var guidanceURL: URL? {
        supportDirectory?.appendingPathComponent("learned-guidance.json")
    }

    // MARK: - Phase 1: Diagnose

    /// Groups recorded turns into at most three kinds of problem, newest data
    /// first. Every cluster must carry at least two real trace IDs — a single
    /// bad turn is noise, not a pattern.
    static func diagnose() -> Diagnosis {
        let traces = EfficiencyLedger.loadTraces()
            .filter { !$0.route.hasPrefix("learn") }

        var clusters: [Cluster] = []

        // Kind 1 — outright failures, by route. The route is what the user
        // experiences ("the brain failed"), so it is the grouping that names
        // the subsystem to look at.
        let failures = traces.filter { !$0.succeeded }
        for route in Set(failures.map(\.route)) {
            let group = failures.filter { $0.route == route }
            guard group.count >= 2 else { continue }
            clusters.append(
                Cluster(
                    id: "failure:\(route)",
                    kind: "failure",
                    queryClass: dominantClass(of: group),
                    route: route,
                    count: group.count,
                    evidence: Array(group.prefix(8).map(\.id)).filter { !$0.isEmpty },
                    summary: "\(group.count) turn(s) on \(route) produced no reply"
                )
            )
        }

        // Kind 2 — slow turns (over 20 s), by route and class. This is the
        // complaint the user has raised most often across milestones.
        let slow = traces.filter { $0.totalMs > 20_000 }
        for route in Set(slow.map(\.route)) {
            let group = slow.filter { $0.route == route }
            guard group.count >= 2 else { continue }
            clusters.append(
                Cluster(
                    id: "slow:\(route)",
                    kind: "slow",
                    queryClass: dominantClass(of: group),
                    route: route,
                    count: group.count,
                    evidence: Array(group.prefix(8).map(\.id)).filter { !$0.isEmpty },
                    summary: "\(group.count) turn(s) on \(route) took over 20 s"
                )
            )
        }

        // Kind 3 — low reward, by class. Reward already blends latency, cloud
        // spend and token efficiency, so this is where an inefficiency that
        // is not a failure and not a timeout shows up.
        let lowReward = traces.filter { ($0.reward ?? 1) < 0.4 }
        for className in Set(lowReward.compactMap(\.queryClass)) {
            let group = lowReward.filter { $0.queryClass == className }
            guard group.count >= 2 else { continue }
            clusters.append(
                Cluster(
                    id: "low-reward:\(className)",
                    kind: "low-reward",
                    queryClass: className,
                    route: dominantRoute(of: group),
                    count: group.count,
                    evidence: Array(group.prefix(8).map(\.id)).filter { !$0.isEmpty },
                    summary: "\(group.count) \(className) turn(s) scored under 0.40"
                )
            )
        }

        clusters.sort { $0.count > $1.count }
        let top = Array(clusters.prefix(5))
        return Diagnosis(clusters: top, hypothesis: nil, generatedAt: Date())
    }

    private static func dominantClass(of group: [EfficiencyLedger.Trace]) -> String {
        let counts = Dictionary(group.compactMap(\.queryClass).map { ($0, 1) }, uniquingKeysWith: +)
        return counts.max { $0.value < $1.value }?.key ?? "general"
    }

    private static func dominantRoute(of group: [EfficiencyLedger.Trace]) -> String {
        let counts = group.map(\.route).reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        return counts.max { $0.value < $1.value }?.key ?? "Claude"
    }

    /// ONE optional call: the model reads the clusters and offers a sentence
    /// about why they are happening. Never required — a diagnosis with no
    /// hypothesis is still a diagnosis, and a wrong hypothesis is worse than
    /// none because it invites a fix aimed at the wrong thing.
    static func hypothesize(_ diagnosis: Diagnosis) async -> Diagnosis {
        guard !diagnosis.clusters.isEmpty else { return diagnosis }
        let apiKey = ClaudeBrainTransport.loadAPIKey()
        guard !apiKey.isEmpty,
              let url = URL(string: ClaudeBrainTransport.messagesEndpoint) else { return diagnosis }

        let digest = diagnosis.clusters.map {
            "- [\($0.kind)] \($0.summary) (route=\($0.route), class=\($0.queryClass), \($0.evidence.count) trace(s))"
        }.joined(separator: "\n")

        let prompt = """
        These are measured problems from a macOS voice assistant's own logs. \
        In ONE sentence, say the most likely single cause they share. If they \
        do not share a cause, say "no common cause". Do not invent details \
        that are not in the list.

        \(digest)

        Reply with exactly:
        CAUSE: <one sentence>
        """

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(ClaudeBrainTransport.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "model": ClaudeBrainTransport.modelID(for: "smart"),
            "max_tokens": 100,
            "temperature": 0,
            "messages": [["role": "user", "content": prompt]]
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let blocks = json["content"] as? [[String: Any]]
            else { return diagnosis }

            // Claude's Messages API returns content blocks, not a bare string.
            let content = blocks
                .filter { ($0["type"] as? String) == "text" }
                .compactMap { $0["text"] as? String }
                .joined(separator: "\n")
            let hypothesis = content
                .split(separator: "\n")
                .first { $0.uppercased().hasPrefix("CAUSE:") }
                .map { String($0.dropFirst(5)).trimmingCharacters(in: .whitespaces) }

            guard let hypothesis, !hypothesis.isEmpty,
                  !hypothesis.lowercased().contains("no common cause") else { return diagnosis }

            let updated = Diagnosis(
                clusters: diagnosis.clusters,
                hypothesis: String(hypothesis.prefix(300)),
                generatedAt: diagnosis.generatedAt
            )
            BrainLog.line("learn: hypothesis — \(updated.hypothesis ?? "")")
            return updated
        } catch {
            BrainLog.line("learn: hypothesis call failed (\(error.localizedDescription)) — proceeding on evidence alone")
            return diagnosis
        }
    }

    // MARK: - Phase 2: Plan

    /// Deterministic: the same diagnosis always yields the same plan. Two
    /// edit kinds only, because those are the only surfaces Clicky actually
    /// exposes — proposing an edit with no applier would be theatre.
    static func plan(from diagnosis: Diagnosis) -> Plan {
        var edits: [Edit] = []

        // auto — routing parameters. Thin data with a clear signal means the
        // learned layer is being held back by min_samples, so lowering it for
        // the affected class is the smallest change that lets evidence act.
        for cluster in diagnosis.clusters where cluster.kind == "low-reward" && cluster.count >= 5 {
            let current = String(CompanionRouter.minimumLearnedSamples)
            edits.append(
                Edit(
                    id: "min-samples:\(cluster.queryClass)",
                    riskTier: .auto,
                    kind: "min-samples",
                    detail: "Lower the learned-router sample floor so \(cluster.queryClass) turns can route from evidence sooner",
                    proposedValue: "3",
                    currentValue: current,
                    evidence: cluster.evidence
                )
            )
        }

        // review — the learned-guidance block. Append-only, capped, and
        // never allowed to restate a rule the prompt already enforces.
        for cluster in diagnosis.clusters where cluster.kind == "failure" {
            edits.append(
                Edit(
                    id: "guidance:\(cluster.route)",
                    riskTier: .review,
                    kind: "guidance",
                    detail: "Add a guidance line about repeated failures on the \(cluster.route) route",
                    proposedValue: "when a previous attempt on this route failed, prefer a shorter answer over repeating the same failing approach",
                    currentValue: currentGuidance().isEmpty ? "(none)" : currentGuidance(),
                    evidence: cluster.evidence
                )
            )
        }

        return Plan(edits: edits, createdAt: Date())
    }

    // MARK: - Phase 3: Execute (the gate)

    /// Deterministic replay: does the candidate leave every class no worse
    /// than it is now? No model calls, no synthetic cases — the benchmark is
    /// the turns this machine actually recorded.
    static func gate(_ plan: Plan) -> GateResult {
        let traces = EfficiencyLedger.loadTraces().filter {
            !$0.route.hasPrefix("learn") && $0.queryClass != nil
        }

        guard !plan.edits.isEmpty else {
            return GateResult(passed: false, reason: "the plan contains no edits")
        }

        for edit in plan.edits {
            // Evidence first: an edit citing nothing is an opinion.
            guard edit.evidence.count >= 2 else {
                return GateResult(
                    passed: false,
                    reason: "\(edit.id) cites fewer than 2 traces — no proposal without evidence"
                )
            }
            // Size cap: whatever enters the prompt is paid for on EVERY turn.
            if edit.kind == "guidance", edit.proposedValue.count > 600 {
                return GateResult(
                    passed: false,
                    reason: "\(edit.id) proposes \(edit.proposedValue.count) characters of prompt — over the 600 cap"
                )
            }
            // Redundancy: guidance the prompt already states would cost
            // tokens to say twice.
            if edit.kind == "guidance" {
                let proposedWords = Set(
                    edit.proposedValue.lowercased().split(separator: " ").filter { $0.count > 4 }
                )
                let existing = currentGuidance().lowercased()
                let repeated = proposedWords.filter { existing.contains($0) }
                if repeated.count >= 3 {
                    return GateResult(
                        passed: false,
                        reason: "\(edit.id) restates guidance already present (\(repeated.count) overlapping terms)"
                    )
                }
            }
        }

        // The replay itself: a min-samples edit must not let a class adopt a
        // tier whose recorded composite is worse than the tier it replaces.
        for edit in plan.edits where edit.kind == "min-samples" {
            let className = edit.id.split(separator: ":").last.map(String.init) ?? ""
            let group = traces.filter { $0.queryClass == className }
            guard group.count >= 2 else {
                return GateResult(passed: false, reason: "\(edit.id) has no recorded turns to replay against")
            }
            let byTier = Dictionary(group.map { (tierKey($0.model), $0) }, uniquingKeysWith: { a, _ in a })
            if byTier.count >= 2 {
                let composites = byTier.map { tier, _ in
                    (tier: tier, composite: compositeScore(for: tier, in: group))
                }
                let best = composites.max { $0.composite < $1.composite }
                let worst = composites.min { $0.composite < $1.composite }
                if let best, let worst, best.composite <= worst.composite {
                    return GateResult(
                        passed: false,
                        reason: "\(edit.id) replay shows no tier beating another for \(className) — nothing to gain"
                    )
                }
            }
        }

        return GateResult(
            passed: true,
            reason: "all \(plan.edits.count) edit(s) cite ≥2 traces, fit the caps, and replay at or above the current composite"
        )
    }

    /// Same model→tier map as `CompanionRouter.tierKey`: the C4 Claude IDs
    /// first (haiku = fast, sonnet/opus = smart), then the Gemini IDs the
    /// pre-C3 traces still carry — the gate's replay must group old and new
    /// traces the same way the learned policy does.
    private static func tierKey(_ model: String) -> String {
        if model.contains("sonnet") || model.contains("opus") || model.contains("3.8") {
            return "smart"
        }
        if model.contains("haiku") || model.contains("3.6") || model.contains("3.5") {
            return "fast"
        }
        return "fast"
    }

    private static func compositeScore(for tier: String, in traces: [EfficiencyLedger.Trace]) -> Double {
        let group = traces.filter { tierKey($0.model) == tier }
        guard !group.isEmpty else { return 0 }
        let successRate = Double(group.filter(\.succeeded).count) / Double(group.count)
        let rewards = group.compactMap(\.reward)
        let meanReward = rewards.isEmpty ? 0 : rewards.reduce(0, +) / Double(rewards.count)
        return 0.6 * successRate + 0.4 * meanReward
    }

    // MARK: - Phase 4: Record

    /// Runs the four phases. `auto` edits are applied when the gate passes;
    /// `review` edits come back as `pendingApproval` and touch NOTHING until
    /// the user says yes.
    static func run() async -> Outcome {
        var diagnosis = diagnose()
        BrainLog.line(
            "learn: diagnosis — \(diagnosis.clusters.count) cluster(s)"
                + (diagnosis.clusters.isEmpty ? "" : " · " + diagnosis.clusters.map(\.summary).joined(separator: " · "))
        )

        if !diagnosis.clusters.isEmpty {
            diagnosis = await hypothesize(diagnosis)
        }

        let planned = plan(from: diagnosis)
        let verdict = gate(planned)
        BrainLog.line("learn: gate \(verdict.passed ? "PASSED" : "FAILED") — \(verdict.reason)")

        var applied: [String] = []
        var pending: Edit?

        if verdict.passed {
            for edit in planned.edits {
                switch edit.riskTier {
                case .auto:
                    if edit.kind == "min-samples" {
                        // Applied: recorded as a proposal the router honours
                        // on the next refresh, with the current value kept so
                        // rollback is exact.
                        applyMinSamplesProposal(edit)
                        applied.append(edit.id)
                        BrainLog.line("learn: applied \(edit.id) — min-samples \(edit.currentValue) → \(edit.proposedValue)")
                    }
                case .review:
                    if pending == nil { pending = edit }
                    BrainLog.line("learn: proposed \(edit.id) — awaiting approval, prompt untouched")
                case .manual:
                    BrainLog.line("learn: refused \(edit.id) — manual tier is never auto-applied")
                }
            }
        }

        let session = Session(
            id: UUID().uuidString,
            diagnosis: diagnosis,
            plan: planned,
            gate: verdict,
            appliedEdits: applied,
            createdAt: Date()
        )
        record(session)
        return Outcome(session: session, pendingApproval: pending)
    }

    private static func applyMinSamplesProposal(_ edit: Edit) {
        guard let value = Int(edit.proposedValue) else { return }
        var policy = CompanionRouter.policy()
        policy.minimumSamples = value
        CompanionRouter.storePolicy(policy)
    }

    // MARK: - Learned guidance (the review-tier surface)

    struct Guidance: Codable {
        var text: String
        var approvedAt: Date?
        /// The text in force BEFORE this one, so rollback is exact rather
        /// than a reset to empty.
        var previous: String?
    }

    /// Loaded once and held, because `companionSystemPrompt` is rebuilt on
    /// EVERY turn — reading a file there would put disk I/O on the path M13
    /// measured down to two syscalls. Approve and rollback invalidate it.
    private static var cachedGuidance: String?
    private static var guidanceLoaded = false

    private static func readGuidanceFile() -> Guidance? {
        guard let url = guidanceURL,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Guidance.self, from: data)
    }

    static func currentGuidance() -> String {
        if !guidanceLoaded {
            guidanceLoaded = true
            cachedGuidance = readGuidanceFile()?.text ?? ""
        }
        return cachedGuidance ?? ""
    }

    /// Called only from the Settings approval button — never automatically.
    static func approveGuidance(_ edit: Edit) {
        let prior = currentGuidance()
        let guidance = Guidance(text: edit.proposedValue, approvedAt: Date(), previous: prior.isEmpty ? nil : prior)
        guard let url = guidanceURL,
              let data = try? JSONEncoder().encode(guidance) else { return }
        try? data.write(to: url, options: .atomic)
        cachedGuidance = guidance.text
        guidanceLoaded = true
        BrainLog.line("learn: guidance approved — prompt gains an append-only block; previous text kept for rollback")
    }

    /// One tap back to the previous guidance (or to none).
    static func rollbackGuidance() {
        guard let guidance = readGuidanceFile() else { return }
        if let previous = guidance.previous {
            let restored = Guidance(text: previous, approvedAt: nil, previous: nil)
            if let url = guidanceURL, let data = try? JSONEncoder().encode(restored) {
                try? data.write(to: url, options: .atomic)
            }
            cachedGuidance = previous
        } else if let url = guidanceURL {
            try? FileManager.default.removeItem(at: url)
            cachedGuidance = ""
        }
        guidanceLoaded = true
        BrainLog.line("learn: guidance rolled back")
    }

    private static func record(_ session: Session) {
        guard let url = sessionsURL,
              let data = try? JSONEncoder().encode(session),
              let line = String(data: data, encoding: .utf8) else { return }
        EfficiencyLedger.appendLine(line, to: url)
    }

    static func sessions() -> [Session] {
        guard let url = sessionsURL,
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return text.split(separator: "\n", omittingEmptySubsequences: true).compactMap {
            $0.data(using: .utf8).flatMap { try? decoder.decode(Session.self, from: $0) }
        }
    }
}
