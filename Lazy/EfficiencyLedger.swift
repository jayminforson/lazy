//
//  EfficiencyLedger.swift
//  Clicky
//
//  M13 — the energy / FLOPs evaluator (OpenJarvis capability 2).
//
//  One JSON line per brain turn in `traces.jsonl`, plus an aggregated
//  report for Home → Settings → Efficiency. Everything is measured on this
//  machine: no network, no key, no root, no new credential (hard rule 2).
//
//  What each number means — and what it deliberately does not claim:
//
//  • ttft / total   what the user feels. ttft is the first token of the pass
//                   whose content actually got spoken, counted from the START
//                   of the turn: a marker round's wait and a proactive web
//                   search are real wait and belong in it.
//  • tokens         server-reported when the server reports them (Ollama
//                   and Claude's native stream always do — Claude reads
//                   input + cache on `message_start`, output on
//                   `message_delta`; the serve bridge records none). The
//                   request body is never touched to ask for tokens
//                   (`stream_options` is not universally supported and a
//                   400 there would break every turn). `completionBytes` is always
//                   recorded so the report falls back to a bytes÷4 estimate
//                   instead of showing a hole, and prefixes it with `~` so an
//                   estimate is never mistaken for a measurement.
//  • appCpuSeconds  getrusage(RUSAGE_SELF) over the window. Exact — what
//                   Clicky itself burned, no assumptions.
//  • systemBusyCpuSeconds
//                   host CPU-load ticks over the same window, scaled by core
//                   count and wall time. This is the column that keeps the
//                   offline route honest: Ollama's inference runs in the
//                   *ollama* daemon, not in Clicky, so a self-only reading
//                   would report every local turn as free. It is whole-Mac, so
//                   anything else running at the time shows up too — the card
//                   says so rather than hiding it.
//  • estimatedJoules
//                   systemBusyCpuSeconds × a documented constant (3.0 J per
//                   busy CPU-second ≈ 3 W per fully busy core). An estimate by
//                   construction: `powermetrics` would give the real figure
//                   and needs root, which this app never asks for. It is
//                   proportional across routes, which is all a ranking needs.
//  • cloudCalls     a count, never a dollar figure. Cloud energy and cloud
//                   cost both happen in somebody else's datacenter, which
//                   this machine cannot measure — inventing a number for it
//                   would be exactly the fabrication M7's truthfulness rule
//                   exists to forbid. The count carries that axis instead.
//
//  Cost on the hot path: two syscalls plus one dispatch to a serial queue.
//  The append never runs on the main actor, and nothing on the recording
//  path reads the file back.
//

import Darwin
import Foundation

enum EfficiencyLedger {

    // MARK: - Storage

    /// Documented estimate, not a measurement — see the file header.
    private static let joulesPerBusyCpuSecond = 3.0

    /// Trim on load so `traces.jsonl` cannot grow without bound. Appends are
    /// the hot path; the rewrite only ever happens when the store is opened
    /// by the Settings page.
    private static let maximumStoredTraces = 600
    private static let trimmedTraceCount = 300

    nonisolated private static let writeQueue = DispatchQueue(
        label: "clicky.efficiency-ledger",
        qos: .utility
    )

    /// One send right for the app's lifetime, taken lazily on first use
    /// (main actor) and never released — leaking one per turn would be a
    /// slow mach-port leak for no gain.
    nonisolated private static let hostPort: host_t = mach_host_self()

    private static var storageURL: URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("com.yourcompany.leanring-buddy", isDirectory: true)
            .appendingPathComponent("traces.jsonl")
    }

    // MARK: - One turn's measurement window

    struct Window {
        let startedAt: TimeInterval
        let appCpuSecondsAtStart: Double
        /// nil when `host_statistics` refuses — the record then falls back to
        /// the app's own CPU time rather than reporting a busy figure it did
        /// not measure.
        let busyTicksAtStart: UInt64?
        let totalTicksAtStart: UInt64?
    }

    /// Opens a window. Cheap enough to call at the top of every turn: one
    /// getrusage read and one mach statistics read.
    static func begin() -> Window {
        let ticks = Self.systemBusyTicks()
        return Window(
            startedAt: ProcessInfo.processInfo.systemUptime,
            appCpuSecondsAtStart: Self.appCPUSeconds(),
            busyTicksAtStart: ticks?.busy,
            totalTicksAtStart: ticks?.total
        )
    }

    /// Closes a window and appends one line. Synchronous and fast; the disk
    /// write is handed to `writeQueue`. Call it from a `defer` so a turn that
    /// throws — a 60 s timeout, a drained 429 ladder, an unreachable local
    /// server — still gets recorded, because that is exactly the turn whose
    /// cost matters.
    static func record(
        route: String,
        model: String,
        window: Window,
        replyText: String?,
        ttftMs: Int?,
        promptTokens: Int?,
        completionTokens: Int?,
        serverComputeMs: Int?,
        cloudCalls: Int,
        searchRounds: Int,
        queryClass: String,
        queryExcerpt: String? = nil
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = max(0, now - window.startedAt)
        let appCpuSeconds = max(0, Self.appCPUSeconds() - window.appCpuSecondsAtStart)

        var systemBusyCpuSeconds = appCpuSeconds
        if let startBusy = window.busyTicksAtStart,
           let startTotal = window.totalTicksAtStart,
           let ticks = Self.systemBusyTicks(),
           ticks.total > startTotal,
           ticks.busy >= startBusy {
            let busyTicks = Double(ticks.busy - startBusy)
            let totalTicks = Double(ticks.total - startTotal)
            let busyFraction = min(1, max(0, busyTicks / totalTicks))
            let cores = Double(ProcessInfo.processInfo.activeProcessorCount)
            systemBusyCpuSeconds = busyFraction * cores * elapsed
        }

        let totalMs = Int(elapsed * 1000)
        let trace = Trace(
            id: UUID().uuidString,
            timestamp: Date(),
            route: route,
            model: model,
            succeeded: replyText != nil,
            queryClass: queryClass,
            ttftMs: ttftMs,
            totalMs: totalMs,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            completionBytes: replyText?.utf8.count ?? 0,
            serverComputeMs: serverComputeMs,
            appCpuSeconds: appCpuSeconds,
            systemBusyCpuSeconds: systemBusyCpuSeconds,
            estimatedJoules: systemBusyCpuSeconds * Self.joulesPerBusyCpuSecond,
            cloudCalls: cloudCalls,
            searchRounds: searchRounds,
            reward: CompanionRouter.reward(
                totalMilliseconds: totalMs,
                cloudCalls: cloudCalls,
                promptTokens: promptTokens,
                completionTokens: completionTokens
            ),
            feedback: nil,
            // Scrubbed on the way in, not on the way out: the file is read by
            // drills and by the teacher, so redaction must already have
            // happened before the bytes land. The reply is already in hand
            // here — only the query had to be threaded down from `respond()`,
            // which is the one place that still holds the raw utterance.
            queryExcerpt: queryExcerpt.map(Self.scrubbedExcerpt),
            replyExcerpt: replyText.map(Self.scrubbedExcerpt)
        )

        // Evidence channel: one line per turn so a latency or cost report can
        // start at brain.log like every other finding (M4.5d rule), without
        // adding console noise on top of the existing `⏱` lines. Logged before
        // the file write so a store problem can never cost us the evidence.
        let ttftDescription = ttftMs.map { "\($0)ms" } ?? "n/a"
        let tokensDescription = completionTokens.map { "\($0)" }
            ?? "≈\(trace.completionBytes / 4)"
        BrainLog.line(
            "eff: \(route) · \(model) class=\(queryClass) ttft=\(ttftDescription) total=\(trace.totalMs)ms "
                + "tok=\(tokensDescription) cpu=\(String(format: "%.2f", trace.appCpuSeconds))s "
                + "busy=\(String(format: "%.2f", trace.systemBusyCpuSeconds))s "
                + "J=\(String(format: "%.1f", trace.estimatedJoules)) "
                + "cloud=\(trace.cloudCalls) reward=\(String(format: "%.2f", trace.reward ?? 0)) "
                + "ok=\(trace.succeeded ? "yes" : "no")"
        )

        guard let url = Self.storageURL,
              let data = try? JSONEncoder().encode(trace),
              let line = String(data: data, encoding: .utf8) else { return }
        Self.writeQueue.async { Self.appendLine(line, to: url) }
    }

    /// M14 — bounded, scrubbed excerpts so the judge and the diagnostic
    /// teacher have something to actually read. A score without the question
    /// and answer behind it is a number, not evidence.
    ///
    /// Capped because `traces.jsonl` is a store, not an archive: 300 lines ×
    /// two short excerpts stays under 200 KB, and anything longer than the cap
    /// cannot be the part that matters most (the opening of an exchange).
    nonisolated static let maximumExcerptCharacters = 300

    /// Redacts anything key-shaped before it reaches disk. Hard rule 2 says
    /// credentials are never logged, and a user CAN paste a key into chat —
    /// storing their words verbatim would put it in a file the drill reads.
    ///
    /// Deliberately no regex (M12 removed per-message `NSRegularExpression`
    /// builds for exactly this reason): no natural English word is 24+
    /// characters, so a run that long is a token, a hash or a URL fragment —
    /// all safe to drop. The two known key prefixes are checked first so a
    /// short key still goes.
    nonisolated static func scrubbedExcerpt(_ text: String) -> String {
        guard !text.isEmpty else { return "" }

        var scrubbed = text
        for prefix in ["oc_sk_", "AIza"] {
            if let range = scrubbed.range(of: prefix) {
                let tail = String(scrubbed[range.upperBound...])
                var redacted = ""
                for character in tail {
                    if character.isLetter || character.isNumber || character == "_" || character == "-" {
                        redacted.append(character)
                    } else { break }
                }
                if !redacted.isEmpty {
                    scrubbed = scrubbed.replacingOccurrences(of: prefix + redacted, with: prefix + "[redacted]")
                }
            }
        }

        var result = ""
        var run = ""
        for character in scrubbed {
            if character.isLetter || character.isNumber || character == "_" || character == "-" {
                run.append(character)
            } else {
                if run.count >= 24 { result += "[redacted]" } else { result += run }
                result.append(character)
                run = ""
            }
        }
        if run.count >= 24 { result += "[redacted]" } else { result += run }

        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > Self.maximumExcerptCharacters else { return trimmed }
        return String(trimmed.prefix(Self.maximumExcerptCharacters)) + "…"
    }

    // MARK: - Measurement primitives

    private static func appCPUSeconds() -> Double {
        var usage = rusage()
        _ = getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
        let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
        return user + system
    }

    /// Whole-Mac busy + total CPU ticks, read as a ratio of deltas so the
    /// (unknown to us) tick rate cancels out — no constant needed to turn
    /// ticks into seconds here.
    private static func systemBusyTicks() -> (busy: UInt64, total: UInt64)? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(Self.hostPort, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        // Darwin's cpu_ticks order: USER, SYSTEM, IDLE, NICE.
        let user = UInt64(info.cpu_ticks.0)
        let system = UInt64(info.cpu_ticks.1)
        let idle = UInt64(info.cpu_ticks.2)
        let nice = UInt64(info.cpu_ticks.3)
        let busy = user + system + nice
        return (busy, busy + idle)
    }

    /// Append-only, never on the main actor, never throws. Internal (M2 access
    /// rule) so `TraceJudge` writes its verdicts through this same serial
    /// queue rather than opening a second writer on the same directory.
    nonisolated static func appendLine(_ line: String, to url: URL) {
        let manager = FileManager.default
        if !manager.fileExists(atPath: url.path) {
            manager.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        _ = handle.seekToEndOfFile()
        try? handle.write(contentsOf: Data((line + "\n").utf8))
        try? handle.close()
    }

    // MARK: - Reading the store back

    /// Internal (not private) because `CompanionRouter.refreshPolicy` reads
    /// the same store — the M2 access rule: cross-file callers cannot see
    /// `private`, so the shared surface is demoted rather than duplicated.
    static func loadTraces() -> [Trace] {
        guard let url = Self.storageURL,
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return [] }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        let decoder = JSONDecoder()
        var decoded = lines.compactMap { line -> Trace? in
            guard let lineData = line.data(using: .utf8) else { return nil }
            return try? decoder.decode(Trace.self, from: lineData)
        }

        if lines.count > Self.maximumStoredTraces {
            let kept = lines.suffix(Self.trimmedTraceCount).joined(separator: "\n") + "\n"
            if let keptData = kept.data(using: .utf8) {
                try? keptData.write(to: url, options: .atomic)
            }
            decoded = Array(decoded.suffix(Self.trimmedTraceCount))
        }

        // M14 — join the judge's verdicts. Feedback arrives after the turn it
        // scores (the judge runs on a sample, off the hot path), so it lives in
        // its own append-only file and is merged on read. `traces.jsonl` is
        // never rewritten to receive it.
        let feedbackByID = Self.loadFeedbackByID()
        guard !feedbackByID.isEmpty else { return decoded }
        return decoded.map { trace in
            var joined = trace
            if joined.feedback == nil, !joined.id.isEmpty, let score = feedbackByID[joined.id] {
                joined.feedback = score
            }
            return joined
        }
    }

    private static var feedbackFileURL: URL? {
        Self.storageURL?.deletingLastPathComponent().appendingPathComponent("feedback.jsonl")
    }

    private static func loadFeedbackByID() -> [String: Double] {
        guard let url = Self.feedbackFileURL,
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return [:] }

        let decoder = JSONDecoder()
        var scores: [String: Double] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let lineData = line.data(using: .utf8),
                  let entry = try? decoder.decode(FeedbackEntry.self, from: lineData) else { continue }
            scores[entry.traceID] = entry.feedback
        }
        return scores
    }

    /// M14 — the judge's write path. One verdict per line, through the same
    /// serial queue a turn records on, so a scored turn and its score can
    /// never interleave a partial write.
    static func recordFeedback(traceID: String, score: Double, judge: String, note: String?) {
        guard !traceID.isEmpty else { return }
        let entry = FeedbackEntry(
            traceID: traceID,
            feedback: min(1, max(0, score)),
            judge: judge,
            note: note,
            timestamp: Date()
        )
        guard let url = Self.feedbackFileURL,
              let data = try? JSONEncoder().encode(entry),
              let line = String(data: data, encoding: .utf8) else { return }
        Self.writeQueue.async { Self.appendLine(line, to: url) }
    }

    /// One row per route + model, most-used first.
    static func report() -> [RouteSummary] {
        let traces = Self.loadTraces()
        guard !traces.isEmpty else { return [] }

        var grouped: [String: [Trace]] = [:]
        for trace in traces {
            grouped["\(trace.route) · \(trace.model)", default: []].append(trace)
        }

        return grouped.map { key, group -> RouteSummary in
            let failures = group.filter { !$0.succeeded }.count
            let unreported = group.filter { $0.completionTokens == nil }.count
            return RouteSummary(
                id: key,
                route: group[0].route,
                model: group[0].model,
                count: group.count,
                medianTtftMs: Self.median(group.compactMap { $0.ttftMs.map(Double.init) }),
                medianTotalMs: Self.median(group.map { Double($0.totalMs) }) ?? 0,
                medianTokensPerSecond: Self.median(group.compactMap { Self.tokensPerSecond($0) }),
                usedTokenEstimates: unreported > 0,
                medianCpuSeconds: Self.median(group.map(\.appCpuSeconds)) ?? 0,
                medianJoules: Self.median(group.map(\.estimatedJoules)) ?? 0,
                medianCloudCalls: Self.median(group.map { Double($0.cloudCalls) }) ?? 0,
                failurePercent: Int((Double(failures) / Double(group.count) * 100).rounded())
            )
        }
        .sorted {
            $0.count == $1.count ? $0.id < $1.id : $0.count > $1.count
        }
    }

    private static func tokensPerSecond(_ trace: Trace) -> Double? {
        guard let ttft = trace.ttftMs, ttft >= 0, trace.totalMs > ttft else { return nil }
        // Server-reported when available; bytes÷4 otherwise (see header).
        let tokens = Double(trace.completionTokens ?? trace.completionBytes / 4)
        guard tokens > 0 else { return nil }
        return tokens / (Double(trace.totalMs - ttft) / 1000)
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let count = sorted.count
        if count % 2 == 1 { return sorted[count / 2] }
        return (sorted[count / 2 - 1] + sorted[count / 2]) / 2
    }

    static func seconds(_ milliseconds: Double) -> String {
        if milliseconds >= 10_000 {
            return String(format: "%.1f s", milliseconds / 1000)
        }
        return String(format: "%.2f s", milliseconds / 1000)
    }

    // MARK: - Types

    struct Trace: Codable {
        /// M14 — stable key so the judge's feedback can be joined back onto
        /// the turn it scored. Empty on every line written before M14.
        let id: String
        let timestamp: Date
        let route: String
        let model: String
        let succeeded: Bool
        /// M14 — `CompanionRouter.QueryClass.rawValue`. The router's learned
        /// layer groups on this; without it there is nothing to learn from.
        let queryClass: String?
        let ttftMs: Int?
        let totalMs: Int
        let promptTokens: Int?
        let completionTokens: Int?
        let completionBytes: Int
        /// Ollama's own `prompt_eval_duration + eval_duration`, reported by
        /// the server. Informational only — it is wall time at unknown
        /// parallelism, so it is never used to derive joules.
        let serverComputeMs: Int?
        let appCpuSeconds: Double
        let systemBusyCpuSeconds: Double
        let estimatedJoules: Double
        let cloudCalls: Int
        let searchRounds: Int
        /// M14 — `HeuristicRewardFunction` in [0, 1], computed at record time
        /// from figures this machine measured. Never nil on a new line.
        let reward: Double?
        /// M14 — the judge's quality score, written LATER to `feedback.jsonl`
        /// and joined in at read time. `traces.jsonl` stays append-only.
        var feedback: Double?
        /// M14 — bounded, scrubbed openings of the exchange (see
        /// `scrubbedExcerpt`). Absent on pre-M14 lines. These are what the
        /// judge reads and what the diagnostic teacher cites; without them a
        /// failure cluster is a count, not a finding.
        let queryExcerpt: String?
        let replyExcerpt: String?

        /// Every key the wire format has ever carried. Declared explicitly
        /// because `init(from:)` is hand-written below and must stay in step
        /// with `encode(to:)`.
        enum CodingKeys: String, CodingKey {
            case id, timestamp, route, model, succeeded, queryClass
            case ttftMs, totalMs, promptTokens, completionTokens, completionBytes
            case serverComputeMs, appCpuSeconds, systemBusyCpuSeconds
            case estimatedJoules, cloudCalls, searchRounds, reward, feedback
            case queryExcerpt, replyExcerpt
        }

        /// Hand-written so lines recorded by M13 — which predate `id`,
        /// `queryClass`, `reward`, `feedback` and the excerpts — keep decoding
        /// instead of being silently dropped by `try?`. Losing that history
        /// would leave the router with nothing to learn from on the first run.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
            timestamp = try container.decode(Date.self, forKey: .timestamp)
            route = try container.decode(String.self, forKey: .route)
            model = try container.decode(String.self, forKey: .model)
            succeeded = try container.decode(Bool.self, forKey: .succeeded)
            queryClass = try container.decodeIfPresent(String.self, forKey: .queryClass)
            ttftMs = try container.decodeIfPresent(Int.self, forKey: .ttftMs)
            totalMs = try container.decode(Int.self, forKey: .totalMs)
            promptTokens = try container.decodeIfPresent(Int.self, forKey: .promptTokens)
            completionTokens = try container.decodeIfPresent(Int.self, forKey: .completionTokens)
            completionBytes = try container.decode(Int.self, forKey: .completionBytes)
            serverComputeMs = try container.decodeIfPresent(Int.self, forKey: .serverComputeMs)
            appCpuSeconds = try container.decode(Double.self, forKey: .appCpuSeconds)
            systemBusyCpuSeconds = try container.decode(Double.self, forKey: .systemBusyCpuSeconds)
            estimatedJoules = try container.decode(Double.self, forKey: .estimatedJoules)
            cloudCalls = try container.decode(Int.self, forKey: .cloudCalls)
            searchRounds = try container.decode(Int.self, forKey: .searchRounds)
            reward = try container.decodeIfPresent(Double.self, forKey: .reward)
            feedback = try container.decodeIfPresent(Double.self, forKey: .feedback)
            queryExcerpt = try container.decodeIfPresent(String.self, forKey: .queryExcerpt)
            replyExcerpt = try container.decodeIfPresent(String.self, forKey: .replyExcerpt)
        }

        init(
            id: String,
            timestamp: Date,
            route: String,
            model: String,
            succeeded: Bool,
            queryClass: String?,
            ttftMs: Int?,
            totalMs: Int,
            promptTokens: Int?,
            completionTokens: Int?,
            completionBytes: Int,
            serverComputeMs: Int?,
            appCpuSeconds: Double,
            systemBusyCpuSeconds: Double,
            estimatedJoules: Double,
            cloudCalls: Int,
            searchRounds: Int,
            reward: Double?,
            feedback: Double?,
            queryExcerpt: String?,
            replyExcerpt: String?
        ) {
            self.id = id
            self.timestamp = timestamp
            self.route = route
            self.model = model
            self.succeeded = succeeded
            self.queryClass = queryClass
            self.ttftMs = ttftMs
            self.totalMs = totalMs
            self.promptTokens = promptTokens
            self.completionTokens = completionTokens
            self.completionBytes = completionBytes
            self.serverComputeMs = serverComputeMs
            self.appCpuSeconds = appCpuSeconds
            self.systemBusyCpuSeconds = systemBusyCpuSeconds
            self.estimatedJoules = estimatedJoules
            self.cloudCalls = cloudCalls
            self.searchRounds = searchRounds
            self.reward = reward
            self.feedback = feedback
            self.queryExcerpt = queryExcerpt
            self.replyExcerpt = replyExcerpt
        }
    }

    /// One judge verdict, written by `TraceJudge` to its own append-only
    /// file so a late score never rewrites (or races) a recorded turn.
    struct FeedbackEntry: Codable {
        let traceID: String
        let feedback: Double
        let judge: String
        let note: String?
        let timestamp: Date
    }

    struct RouteSummary: Identifiable, Equatable {
        let id: String
        let route: String
        let model: String
        let count: Int
        let medianTtftMs: Double?
        let medianTotalMs: Double
        let medianTokensPerSecond: Double?
        /// True when at least one turn in the group had no server-reported
        /// token count, so the tok/s figure leans on the bytes÷4 estimate.
        let usedTokenEstimates: Bool
        let medianCpuSeconds: Double
        let medianJoules: Double
        let medianCloudCalls: Double
        let failurePercent: Int

        var title: String { "\(route) · \(model)" }

        var timingLine: String {
            var parts = ["\(count) turn(s)"]
            if let ttft = medianTtftMs {
                parts.append("first token \(EfficiencyLedger.seconds(ttft))")
            }
            parts.append("total \(EfficiencyLedger.seconds(medianTotalMs))")
            if let tokensPerSecond = medianTokensPerSecond {
                let approximate = usedTokenEstimates ? "~" : ""
                parts.append("\(approximate)\(Int(tokensPerSecond.rounded())) tok/s")
            }
            return parts.joined(separator: " · ")
        }

        var costLine: String {
            var parts = [
                String(format: "%.1f CPU-s", medianCpuSeconds),
                "~\(Int(medianJoules.rounded())) J",
                "\(Int(medianCloudCalls.rounded())) cloud call(s)"
            ]
            if failurePercent > 0 {
                parts.append("\(failurePercent)% failed")
            }
            return parts.joined(separator: " · ")
        }
    }
}
