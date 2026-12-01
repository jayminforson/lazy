import AppKit
import Foundation

/// Primary brain transport (C1 of the Claude migration): Anthropic's
/// Messages API called NATIVELY (SSE streaming, prompt caching, vision via
/// base64 image blocks). Link #1 of the chat chain since C1; the Gemini
/// transport it replaced was deleted at C4, and C3 already gave every side
/// task (mail summaries, drafts, the M14 judge, spec search) its own
/// Claude-native request block.
///
/// Chain order (locked): Claude direct → Cloudflare worker → Ollama final
/// rung (the opencode serve link was removed).
///
/// Native Messages API only, deliberately (researched before building):
/// the OpenAI-compat surface is officially non-production and 400s on
/// `temperature < 1` (EmailDraftService sends 0.3), and prompt caching —
/// reads cost ~10% of input — exists only on the native surface. The
/// system block carries `cache_control` so the ~big system prompt
/// (capability + skill catalogs) is written once and read back cheaply
/// every turn (512-token minimum on 5-series models; this prompt clears
/// it comfortably).
///
/// API key (one of exactly two allowed credentials, never logged):
///   1. `~/Library/Application Support/com.yourcompany.leanring-buddy/claude-api-key`
///   2. UserDefaults `clickyClaudeAPIKey`
///
/// On 429 the transport walks down one rung at a time — smart → fast —
/// each model tried once before the link yields, and one same-model retry
/// covers transient server failures (500/502/503/504/529), mirroring the
/// Gemini transport's M7 semantics so a provider blip can't silently hand
/// the turn to a fallback brain.
@MainActor
final class ClaudeBrainTransport {

    // MARK: - Configuration

    /// Native Messages endpoint (SSE streaming, `x-api-key` auth).
    static let messagesEndpoint = "https://api.anthropic.com/v1/messages"

    /// Required request header — every Messages call pins an API version.
    /// Internal (not private): the C2 agent tool loop sets the same header.
    static let anthropicVersion = "2023-06-01"

    /// Semantic picker choices (same "fast"/"smart" keys the panel stores)
    /// mapped to Claude model IDs — the C1 tier map (user decision):
    /// "fast" = haiku for everyday turns, "smart" = sonnet for hard
    /// questions. opus is deliberately absent from every ladder: it is the
    /// EXPENSIVE rung ($4/$20) and never a rescue target. M14's router
    /// keys are unchanged — only this map moved. Prints at launch
    /// (`🧠 Claude direct: enabled (fast=…, smart=…)`).
    private static let modelIDBySemanticChoice: [String: String] = [
        "fast": "claude-haiku-5-5",
        "smart": "claude-sonnet-5-5"
    ]

    /// Rate-limit demotion target — the fast tier (haiku).
    private static let fallbackModelID = "claude-haiku-5-5"

    /// `max_tokens` is REQUIRED by the native Messages API (the Gemini
    /// path sent none). Claude 5 models may think before their text, and
    /// thinking tokens count against this budget, so both tiers get real
    /// headroom; the cap is billed only when actually consumed. 16384 was
    /// probe-verified against both tiers on 2026-11-26 (200 on haiku and
    /// sonnet with this exact value).
    private static let maximumResponseTokens = 16384

    // MARK: - 429 drain memory

    /// Same shape as the Gemini transport's M11 cooldown: a drained model
    /// cools down (base 3 min, doubling per consecutive strike, 30 min cap)
    /// so later turns skip straight to a live rung instead of paying a
    /// doomed probe's round-trip, and a success clears the state.
    private static var rateLimitCooldownUntilUptime: [String: Double] = [:]
    private static var rateLimitStrikes: [String: Int] = [:]
    private static let rateLimitCooldownBaseSeconds: Double = 180
    private static let rateLimitCooldownCapSeconds: Double = 1800

    /// True while a model is still cooling down from an earlier 429.
    private static func isModelCoolingDown(_ modelID: String) -> Bool {
        guard let untilUptime = rateLimitCooldownUntilUptime[modelID] else { return false }
        return ProcessInfo.processInfo.systemUptime < untilUptime
    }

    /// A 429 arms (or extends) the model's cooldown with exponential backoff.
    private static func noteRateLimit(_ modelID: String) {
        let strikes = (rateLimitStrikes[modelID] ?? 0) + 1
        rateLimitStrikes[modelID] = strikes
        let cooldownSeconds = min(
            rateLimitCooldownBaseSeconds * pow(2.0, Double(strikes - 1)),
            rateLimitCooldownCapSeconds
        )
        rateLimitCooldownUntilUptime[modelID] = ProcessInfo.processInfo.systemUptime + cooldownSeconds
        BrainLog.line("pass: \(modelID) cooling down \(Int(cooldownSeconds))s after 429 #\(strikes)")
    }

    /// A successful pass proves the tier recovered — forget its drain state.
    private static func noteRateLimitCleared(_ modelID: String) {
        rateLimitStrikes[modelID] = 0
        rateLimitCooldownUntilUptime[modelID] = nil
    }

    /// Per-pass idle timeout (M4.5d semantics): URLSession's timeoutInterval
    /// resets on every received chunk, so 60 s of TOTAL silence bounds a
    /// wedged stream while a healthy token stream never trips it. The
    /// turn watchdog below caps the whole turn regardless.
    private static let requestTimeoutInSeconds: TimeInterval = 60

    /// Whole-turn hard deadline (M4.5d): search + up to three passes race
    /// this wall clock so a stalled link can never hold the turn open.
    private static let turnDeadlineSeconds: Double = 240

    // MARK: - Conversation-history storage (M8)

    /// BASE defaults key for persisted brain history. **The bytes are
    /// FROZEN** at the M8 value even though the name says "gemini": every
    /// conversation's memory lives at `<base>.<uuid>`, so renaming the base
    /// would orphan all of it. C4 keeps these exact bytes when the Gemini
    /// file is deleted (this transport is their new and only home).
    private static let historyUserDefaultsKey = "geminiBrainConversationHistory"

    /// One conversation's brain-history defaults key. Internal (not
    /// private): +Conversations deletes the same storage on evict/delete
    /// (M2 access rule).
    static func historyKey(for conversationID: UUID) -> String {
        historyUserDefaultsKey + "." + conversationID.uuidString
    }

    /// Migration support (reads/writes the same blob Gemini's statics did —
    /// one store, one key, both transports interop'd during C1–C3).
    static func legacyHistoryData() -> Data? {
        UserDefaults.standard.data(forKey: historyUserDefaultsKey)
    }

    static func removeLegacyHistoryData() {
        UserDefaults.standard.removeObject(forKey: historyUserDefaultsKey)
    }

    static func storeHistoryData(_ data: Data, for conversationID: UUID) {
        UserDefaults.standard.set(data, forKey: historyKey(for: conversationID))
    }

    static func deleteBrainHistory(for conversationID: UUID) {
        UserDefaults.standard.removeObject(forKey: historyKey(for: conversationID))
    }

    /// Cap on persisted messages (user + assistant turns, always stored in
    /// pairs). Oldest pairs drop off first so prefill stays bounded forever.
    private static let maximumHistoryMessageCount = 60

    /// Byte budget on the same history (M7): the count cap alone let 60
    /// long messages reach 54 KB of replayed context. Oldest pairs drop
    /// until the encoded history fits.
    private static let maximumHistoryByteCount = 14 * 1024

    // MARK: - Key loading

    /// Application Support subdirectory + file that holds the API key
    /// (chmod 600 by convention — file permissions are the user's to set).
    private static let keyDirectoryName = "com.yourcompany.leanring-buddy"
    private static let keyFileName = "claude-api-key"

    /// UserDefaults fallback for the key (documented second location).
    private static let apiKeyUserDefaultsKey = "clickyClaudeAPIKey"

    // MARK: - Vision size guard

    /// Claude rejects oversized images (5 MB ceiling; the safe threshold
    /// below also keeps the BASE64 form — ×1.33 — under it, whichever
    /// interpretation the API applies). A Retina multi-monitor capture can
    /// cross it, so anything over is downscaled to `maximumImageEdgePixels`
    /// (Anthropic's recommended longest edge) before encoding. Under-budget
    /// images ride byte-identical to what the Gemini link used to send —
    /// the guard fires on the pathological case only.
    private static let maximumImageBytes = 3_500_000

    /// Anthropic's recommended longest edge for vision inputs.
    private static let maximumImageEdgePixels = 1568

    // MARK: - Freshness hook (M4, carried over verbatim)

    /// Appended ONLY to this transport's system prompt. The serve/worker
    /// fallback links never see the marker format, so a failed-over turn
    /// can never leak a raw [SEARCH: ...] into speech. Byte-identical to
    /// the Gemini transport's copy — same hook, same behavior, C1 changed
    /// the brain underneath it, not the protocol.
    private static let currentInfoSearchInstruction = """
    current information (web search hook):
    your training data has a cutoff; today's date is stated in your prompt. whenever your answer depends on anything that might have changed since your training data — news, weather, sports scores, prices, versions and releases, rankings, "latest", "today", "this week", who won, what's new — reply with EXACTLY this and nothing else, as your entire reply:
    [SEARCH: <short web search query>]
    the app runs the web search and sends the results back to you; then you answer naturally using them. the marker must be the very first characters of your reply — no apology, no preamble, no sentence before it, and nothing after it. never combine it with other tags like [TASK:] or [GUI:], and never use it for questions about their screen, app control, or knowledge you're sure hasn't changed.
    """

    // MARK: - State

    /// Loaded once at init; empty means "transport not configured" and the
    /// chain starts at the Cloudflare worker instead. Never logged anywhere.
    private let apiKey: String

    /// Text-only conversation history (roles + text content; old screenshots
    /// are never re-sent — every turn carries a fresh capture anyway).
    private var conversationHistoryMessages: [ConversationHistoryMessage]

    /// The defaults key the history above persists to; nil = no
    /// conversation active (fresh chat: empty memory, nothing written).
    private var historyStorageKey: String?

    /// Same JSON shape as Gemini's store — the two interop'd over one blob
    /// through C3, so no persisted history was orphaned at C4.
    private struct ConversationHistoryMessage: Codable {
        let role: String
        let content: String
    }

    enum TransportError: LocalizedError {
        case rateLimited
        case httpFailure(statusCode: Int, bodySnippet: String)
        case streamError(message: String)
        case emptyReply
        /// M4.5d turn watchdog: the whole turn blew its hard wall clock —
        /// cancelled, never left hanging.
        case turnTimedOut(seconds: Int)

        var errorDescription: String? {
            switch self {
            case .rateLimited:
                // Wording carries "rate limit" so classifyResponseError's
                // shared rate-limit branch matches this link too.
                return "Claude API rate limit hit (429)"
            case .httpFailure(let statusCode, let bodySnippet):
                return "Claude HTTP \(statusCode): \(bodySnippet)"
            case .streamError(let message):
                return "Claude stream error: \(message)"
            case .emptyReply:
                return "Claude returned an empty reply"
            case .turnTimedOut(let seconds):
                return "Claude brain turn timed out after \(seconds)s"
            }
        }

        /// True when retrying with a demoted (cheaper) model is worthwhile.
        var shouldDemoteModel: Bool {
            if case .rateLimited = self { return true }
            return false
        }
    }

    init() {
        apiKey = Self.loadAPIKey()
        // No history at launch: the sheet opens on a fresh chat and
        // activateBrainHistory(for:) loads a conversation's memory when it
        // is opened or created by its first turn (M8).
        conversationHistoryMessages = []

        if apiKey.isEmpty {
            print("🧠 Claude direct: disabled (no API key) — chain starts at the Cloudflare worker")
        } else {
            print("🧠 Claude direct: enabled (fast=\(Self.modelIDBySemanticChoice["fast"] ?? ""), smart=\(Self.modelIDBySemanticChoice["smart"] ?? ""))")
        }
    }

    /// True when a key is present — `CompanionManager` skips attempt #1 otherwise.
    var isConfigured: Bool { !apiKey.isEmpty }

    // MARK: - Public API

    /// Mirrors the retired opencode serve client's `analyzeScreenshots` (and the Gemini
    /// transport it replaces): streams the reply through the same sentence/
    /// display callbacks and returns the same `StreamedReply` shape.
    ///
    /// M4.5d watchdog semantics carried over verbatim: the whole turn
    /// (proactive search + up to three model passes) races a hard wall
    /// clock. On expiry the in-flight turn is cancelled; `respond`'s catch
    /// falls through the chain, and a whole-chain failure is spoken
    /// honestly. User interrupts stay interrupts: only a FIRED watchdog
    /// converts the cancellation into a timeout error.
    func analyzeScreenshots(
        images: [(data: Data, label: String)],
        systemPrompt: String,
        semanticModelChoice: String,
        userPrompt: String,
        queryClass: String = "general",
        queryExcerpt: String? = nil,
        conversationSeed: String? = nil,
        searchQueryHint: String? = nil,
        toolSession: ChatToolSession? = nil,
        historyUserText: String? = nil,
        onSentenceReady: ((String) -> Void)? = nil,
        onDelta: ((String) -> Void)? = nil
    ) async throws -> StreamedReply {
        let turnTask = Task {
            try await runChatTurn(
                images: images,
                systemPrompt: systemPrompt,
                semanticModelChoice: semanticModelChoice,
                userPrompt: userPrompt,
                queryClass: queryClass,
                queryExcerpt: queryExcerpt,
                conversationSeed: conversationSeed,
                searchQueryHint: searchQueryHint,
                toolSession: toolSession,
                historyUserText: historyUserText,
                onSentenceReady: onSentenceReady,
                onDelta: onDelta
            )
        }
        let watchdog = Task { () -> Bool in
            try? await Task.sleep(nanoseconds: UInt64(Self.turnDeadlineSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return false }
            let seconds = Int(Self.turnDeadlineSeconds)
            print("🛑 Claude direct: turn deadline (\(seconds)s) — cancelling the brain turn")
            BrainLog.line("claude: TURN DEADLINE \(seconds)s — cancelling")
            LazyAnalytics.trackResponseError(error: "claude-turn-deadline")
            turnTask.cancel()
            return true
        }
        defer { watchdog.cancel() }
        do {
            return try await turnTask.value
        } catch is CancellationError {
            // An outer cancel (user interrupt) cascades into BOTH children —
            // the watchdog never fired. Only a fired watchdog = real timeout.
            let deadlineFired = await watchdog.value
            if deadlineFired {
                throw TransportError.turnTimedOut(seconds: Int(Self.turnDeadlineSeconds))
            }
            throw CancellationError()
        }
    }

    /// The actual turn (the public entry above wraps it in the watchdog).
    private func runChatTurn(
        images: [(data: Data, label: String)],
        systemPrompt: String,
        semanticModelChoice: String,
        userPrompt: String,
        queryClass: String,
        queryExcerpt: String?,
        conversationSeed: String?,
        searchQueryHint: String?,
        toolSession: ChatToolSession?,
        historyUserText: String?,
        onSentenceReady: ((String) -> Void)?,
        onDelta: ((String) -> Void)?
    ) async throws -> StreamedReply {
        // Text-only mirror of this user turn, appended to history only after
        // the reply succeeds (a failed attempt must not pollute memory).
        // S6 — the user's OWN words, not the enriched prompt: the enriched
        // one carries mail/connector/skill/pointer blocks worth several KB
        // per turn, which filled the 14 KB budget in a few turns and evicted
        // the conversation itself (a voice "yes, send it" then found no
        // draft to send). Screenshot labels are per-turn noise and dropped.
        var historyUserTurnText = ""
        if let conversationSeed, !conversationSeed.isEmpty, conversationHistoryMessages.isEmpty {
            historyUserTurnText += conversationSeed + "\n"
        }
        historyUserTurnText += historyUserText ?? userPrompt
        // What the brain looked up this turn (tool name + input), so a
        // follow-up like "send it" still knows WHICH chat / file / person.
        var toolLookups: [String] = []

        let messages = buildRequestMessages(
            images: images,
            userPrompt: userPrompt,
            conversationSeed: conversationSeed
        )

        let primaryModelID = Self.modelID(for: semanticModelChoice)
        let sentenceStreamer = SentenceStreamer(
            onSentenceReady: onSentenceReady,
            onDelta: onDelta
        )

        print("🧠 Claude direct: model=\(primaryModelID), \(images.count) image(s), history=\(conversationHistoryMessages.count)")
        BrainLog.line("claude: model=\(primaryModelID), \(images.count) image(s), history=\(conversationHistoryMessages.count)")

        let brainStartedAt = ProcessInfo.processInfo.systemUptime
        var passMessages = messages
        // The system prompt lives in its own top-level field (native API),
        // so the search-hook append edits this string instead of messages[0].
        var effectiveSystemPrompt = systemPrompt

        // M4.5b proactive single-pass search (same semantics as Gemini):
        // a high-precision cue match searches BEFORE the first model call,
        // so a current-info ask costs one round-trip. NEVER on a turn where
        // we already searched, success or failure (M4.5d: one search
        // attempt per turn, no exceptions).
        var searchAttemptedAhead = false
        var searchedAhead = false

        // M13 turn bookkeeping — the `defer` below runs on EVERY exit from
        // this function, including a watchdog timeout or a drained 429
        // ladder: a turn that burned 60 s and produced nothing is precisely
        // the turn the evaluator exists to record.
        var searchRoundsUsed = 0
        var finalReplyText = ""
        var passesRun = 0
        var ledgerModelUsed = primaryModelID
        var ledgerTtftMs: Int?
        var ledgerPromptTokens: Int?
        var ledgerCompletionTokens: Int?
        let efficiencyWindow = EfficiencyLedger.begin()
        defer {
            EfficiencyLedger.record(
                route: "Claude",
                model: ledgerModelUsed,
                window: efficiencyWindow,
                replyText: finalReplyText.isEmpty ? nil : finalReplyText,
                ttftMs: ledgerTtftMs,
                promptTokens: ledgerPromptTokens,
                completionTokens: ledgerCompletionTokens,
                serverComputeMs: nil,
                cloudCalls: passesRun,
                searchRounds: searchRoundsUsed + (searchedAhead ? 1 : 0),
                queryClass: queryClass,
                queryExcerpt: queryExcerpt
            )
        }

        if let hint = searchQueryHint, CompanionManager.warrantsProactiveSearch(hint) {
            searchAttemptedAhead = true
            let searchStartedAt = ProcessInfo.processInfo.systemUptime
            let note = await Self.proactiveSearchNote(for: hint)
            let searchMilliseconds = Int((ProcessInfo.processInfo.systemUptime - searchStartedAt) * 1000)
            LazyLatency.mark("web-search")
            let partText: String
            if let note {
                searchedAhead = true
                print("⏱ WebSearch: \(searchMilliseconds)ms (proactive) — answering in one model pass")
                BrainLog.line("websearch: \(searchMilliseconds)ms (proactive) — answering in one model pass")
                partText = note
            } else {
                // M4.5d honest note — the model is TOLD the search failed
                // instead of being left to guess (fabricated freshness was
                // the worst drill output) or pointed at a hook it must not
                // use again.
                print("⏱ WebSearch: \(searchMilliseconds)ms — search unavailable, telling the model not to guess")
                BrainLog.line("websearch: \(searchMilliseconds)ms — search unavailable for \"\(hint.prefix(60))\" — honest note appended")
                partText = Self.searchUnavailableNote
            }
            // Fold the note into the user turn as one more text part — the
            // same shape `userPrompt` uses. content is an ARRAY of parts
            // (screenshots + labels + prompt), so treating it as a String
            // would wipe the screenshots and the question.
            if var lastMessage = passMessages.last, lastMessage["role"] as? String == "user" {
                if var parts = lastMessage["content"] as? [[String: Any]] {
                    parts.append(["type": "text", "text": partText])
                    lastMessage["content"] = parts
                } else {
                    lastMessage["content"] = ((lastMessage["content"] as? String) ?? "") + "\n\n" + partText
                }
                passMessages[passMessages.count - 1] = lastMessage
            }
        }

        // Freshness: the search-hook instruction rides only THIS link's
        // system prompt. Suppressed whenever we already searched (M4.5d).
        // S1 — with chat tools the model has a real web_search tool, so the
        // [SEARCH:] marker hook stays out of its instructions.
        if !searchAttemptedAhead && toolSession == nil {
            effectiveSystemPrompt = effectiveSystemPrompt + "\n\n" + Self.currentInfoSearchInstruction
        }
        if toolSession != nil {
            effectiveSystemPrompt = effectiveSystemPrompt + "\n\n" + ChatToolSession.instruction
        }
        let passTools: [[String: Any]]? = toolSession == nil ? nil : ChatToolSession.definitions
        var toolUseDisabled = false

        // One smart→fast demotion budget shared by every pass (the search
        // rounds below reuse it instead of getting their own).
        var isRunningOnFallbackModel = false

        // The rung ladder walks one rung at a time, each model tried once —
        // smart → fast — skipping any model still cooling down from an
        // earlier 429 (no doomed probe round-trip on a drained tier).
        func runPass(_ passMessages: [[String: Any]]) async throws -> PassOutput {
            let rungs = [primaryModelID, Self.fallbackModelID]
                .reduce(into: [String]()) { accumulated, modelID in
                    if !accumulated.contains(modelID) { accumulated.append(modelID) }
                }
            let startIndex = isRunningOnFallbackModel
                ? (rungs.firstIndex(of: Self.fallbackModelID) ?? 0)
                : 0
            var lastRateLimitError: TransportError?

            for rungIndex in startIndex..<rungs.count {
                let passModelID = rungs[rungIndex]
                let nextRungID = rungIndex + 1 < rungs.count ? rungs[rungIndex + 1] : nil
                if Self.isModelCoolingDown(passModelID) {
                    BrainLog.line("pass: skipping \(passModelID) — cooling down after an earlier 429")
                    continue
                }
                do {
                    let passStartedAt = ProcessInfo.processInfo.systemUptime
                    let passOutput = try await streamCompletion(
                        modelID: passModelID,
                        systemPrompt: effectiveSystemPrompt,
                        messages: passMessages,
                        tools: passTools,
                        disableToolUse: toolUseDisabled,
                        sentenceStreamer: sentenceStreamer,
                        onPassStats: { stats in
                            // Turn-relative ttft: the user waited through
                            // the earlier passes and any web search too, so
                            // that offset belongs in the recorded number.
                            let offsetMilliseconds = Int((passStartedAt - brainStartedAt) * 1000)
                            ledgerModelUsed = stats.modelID
                            ledgerTtftMs = stats.ttftMs >= 0
                                ? offsetMilliseconds + stats.ttftMs
                                : nil
                            ledgerPromptTokens = stats.promptTokens
                            ledgerCompletionTokens = stats.completionTokens
                        }
                    )
                    Self.noteRateLimitCleared(passModelID)
                    if !isRunningOnFallbackModel, passModelID == Self.fallbackModelID {
                        isRunningOnFallbackModel = true
                    }
                    return passOutput
                } catch let transportError as TransportError where transportError.shouldDemoteModel {
                    // Rate limit fires before any content delta streams (no
                    // partial speech to unwind) — record the cooldown and try
                    // the next rung down. A 429 on the fast tier (or on every
                    // rung) rethrows at the end and the link yields.
                    Self.noteRateLimit(passModelID)
                    LazyAnalytics.trackResponseError(error: "claude-429: \(passModelID)")
                    if let nextRungID {
                        print("⚠️ Claude direct: \(passModelID) rate-limited — demoting to \(nextRungID)")
                        BrainLog.line("pass: \(passModelID) rate-limited (429) — retrying on \(nextRungID)")
                    } else {
                        print("⚠️ Claude direct: \(passModelID) rate-limited — no rung left")
                        BrainLog.line("pass: \(passModelID) rate-limited (429) — no rung left")
                    }
                    lastRateLimitError = transportError
                }
            }

            // Every rung either cooled down (no request even made) or refused
            // — yield as a rate limit so the chain falls through instead of
            // hanging. Cooldown-only exhaustion is instant (0 ms).
            throw lastRateLimitError ?? .rateLimited
        }

        // Freshness fallback: a strict [SEARCH: ...] reply means the model
        // still needs the web — search keylessly (WebSearch), feed the
        // results back, let it answer. Marker rounds never touch the
        // streamer, so TTS and the chat bubble only ever see the final real
        // reply. Max two search rounds keeps latency bounded; the proactive
        // path above usually makes this loop run exactly once.
        // S1 — text the model streamed before a tool call. It already
        // reached the sentence streamer, so it stays part of the reply
        // (the spoken prefix must match the returned text).
        var toolRoundText = ""
        var toolRoundsUsed = 0
        while true {
            passesRun += 1
            let passOutput = try await runPass(passMessages)
            let passText = passOutput.text

            // Tool round: run the calls, hand back every result in ONE user
            // message, loop. Never on a max_tokens / refusal stop — a cut-off
            // tool_use may carry truncated input.
            if let toolSession, !passOutput.toolUses.isEmpty, passOutput.stopReason == "tool_use" {
                toolRoundsUsed += 1
                toolRoundText += passText
                // The assistant turn goes back exactly as streamed —
                // thinking blocks (with signatures) included, in order.
                passMessages.append(["role": "assistant", "content": passOutput.contentBlocks])
                var results: [[String: Any]] = []
                for toolUse in passOutput.toolUses {
                    let inputSummary = (try? JSONSerialization.data(withJSONObject: toolUse.input, options: [.sortedKeys]))
                        .flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    toolLookups.append("\(toolUse.name) \(inputSummary.prefix(160))")
                    let outcome = await toolSession.execute(name: toolUse.name, input: toolUse.input)
                    var block: [String: Any] = [
                        "type": "tool_result",
                        "tool_use_id": toolUse.id,
                        "content": outcome.text
                    ]
                    if outcome.isError { block["is_error"] = true }
                    results.append(block)
                }
                if toolRoundsUsed >= Self.maximumToolRounds {
                    // Last round: tools stay defined (they're in the cached
                    // prefix) but tool use is switched off, so the next pass
                    // must answer.
                    toolUseDisabled = true
                    results.append(["type": "text", "text": "(that was the last tool round for this turn — answer now with what you have.)"])
                }
                passMessages.append(["role": "user", "content": results])
                BrainLog.line("claude: tool round \(toolRoundsUsed) — \(passOutput.toolUses.map(\.name).joined(separator: ", "))")
                continue
            }

            guard let searchQuery = Self.extractStrictSearchMarker(from: passText)
                ?? Self.extractAnySearchMarker(from: passText) else {
                finalReplyText = toolRoundText + passText
                if finalReplyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw TransportError.emptyReply
                }
                break
            }
            guard searchRoundsUsed < 2 else {
                // Budget spent — never let the raw marker reach speech.
                print("🌐 brain: search-round budget exhausted — honest fallback line")
                BrainLog.line("brain: search-round budget exhausted — honest fallback line")
                finalReplyText = "my search hook didn't come back with anything — try asking me again in a moment."
                break
            }
            searchRoundsUsed += 1
            print("🌐 brain: [SEARCH: \(searchQuery)] → fetching")
            BrainLog.line("brain: marker round \(searchRoundsUsed) — [SEARCH: \(searchQuery)]")
            let outcomeNote = await Self.searchOutcomeNote(for: searchQuery)
            passMessages.append(["role": "assistant", "content": passText])
            passMessages.append(["role": "user", "content": outcomeNote])
        }

        let brainSeconds = ProcessInfo.processInfo.systemUptime - brainStartedAt
        let searchStatus = searchedAhead ? "searched first" : (searchAttemptedAhead ? "search failed (honest note)" : "no proactive search")
        print(String(
            format: "⏱ Claude brain: %.1fs · %@ · %d model pass(es)",
            brainSeconds,
            searchStatus,
            passesRun
        ))
        BrainLog.line(String(
            format: "claude: turn %.1fs · %@ · %d pass(es) · %d tool round(s)",
            brainSeconds,
            searchStatus,
            passesRun,
            toolRoundsUsed
        ))

        if !toolLookups.isEmpty {
            // In the USER turn (not the reply) so the model never imitates
            // it in its own spoken answers.
            historyUserTurnText += "\n(context: to answer this, Clicky looked up: " + toolLookups.prefix(6).joined(separator: "; ") + ")"
        }
        rememberExchange(userTurnText: historyUserTurnText, replyText: finalReplyText)

        return StreamedReply(
            fullReplyText: finalReplyText,
            alreadySpokenReplyPrefix: sentenceStreamer.alreadySpokenReplyPrefix
        )
    }

    // MARK: - Freshness search hook

    /// Search marker: the reply (trimmed) STARTS with `[SEARCH: ...]` — the
    /// only shape the hold-back logic lets through untouched. Anything after
    /// the marker's first `]` (e.g. a habitual trailing [POINT:none] tag) is
    /// discarded, never searched for.
    private static func extractStrictSearchMarker(from replyText: String) -> String? {
        let trimmedReply = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedReply.lowercased().hasPrefix("[search:") else { return nil }
        guard let closeIndex = trimmedReply.firstIndex(of: "]") else { return nil }
        let queryStartIndex = trimmedReply.index(trimmedReply.startIndex, offsetBy: "[search:".count)
        guard queryStartIndex < closeIndex else { return nil }
        let innerQuery = String(trimmedReply[queryStartIndex..<closeIndex])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !innerQuery.isEmpty else { return nil }
        return innerQuery
    }

    /// Fallback for models that put the marker AFTER prose — the strict
    /// check above would miss it, the marker would reach speech, and no
    /// search would run.
    private static func extractAnySearchMarker(from replyText: String) -> String? {
        let markerPattern = #"\[\s*search:\s*([^\]]+)\]"#
        guard let regex = try? NSRegularExpression(pattern: markerPattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: replyText, range: NSRange(replyText.startIndex..., in: replyText)),
              let queryRange = Range(match.range(at: 1), in: replyText) else {
            return nil
        }
        let innerQuery = String(replyText[queryRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !innerQuery.isEmpty else { return nil }
        return innerQuery
    }

    /// M4.5b results block for a search that ran BEFORE the model call.
    /// Returns nil when the search found nothing — the caller then just
    /// lets the model answer from its own knowledge, never inventing
    /// freshness.
    private static func proactiveSearchNote(for query: String) async -> String? {
        guard let results = await WebSearch.search(query), !results.isEmpty else { return nil }
        let resultLines = results
            .map { "- \($0.title) | \($0.url)\n  \($0.snippet)" }
            .joined(separator: "\n")
        return """
        (web search results for \u{201C}\(query)\u{201D}, fetched just now — trust these over your older knowledge:)
        \(resultLines)

        (times in these results are often stated in another timezone — convert them to the user's local zone before answering)
        """
    }

    /// Keyless search round-trip note for the second pass — honest on
    /// failure (the truthful-failure convention: no invented freshness).
    private static func searchOutcomeNote(for query: String) async -> String {
        guard let results = await WebSearch.search(query), !results.isEmpty else {
            return """
            web search is unavailable right now (the query was: \(query)). answer the user's original question from your own knowledge; if the topic is time-sensitive, briefly say you couldn't verify it online.
            """
        }
        let resultLines = results
            .map { "- \($0.title) | \($0.url)\n  \($0.snippet)" }
            .joined(separator: "\n")
        return """
        web search results for \u{201C}\(query)\u{201D}:
        \(resultLines)

        use these current results to answer the user's original question, in your normal voice and style; when they conflict with your older knowledge, trust the results. times in these results are often stated in another timezone — convert them to the user's local zone before answering. this turn's search budget is spent: never emit a search marker again, answer from these results.
        """
    }

    /// M4.5d — what the model is told when a cue-matched search came back
    /// empty. Never mentions the marker (mentioning the hook invites using
    /// it).
    private static let searchUnavailableNote = """
    (web search is UNAVAILABLE right now — the search engines did not answer, so there is nothing current to check. do NOT guess times, scores, prices, versions, or other live facts. answer from the date and time context only when you safely can, and when the question truly needs today's live information, say plainly that you couldn't verify it online.)
    """

    // MARK: - Request building

    /// History (text-only) + the current user turn as content BLOCKS —
    /// the native API's shape: images are `image` blocks with base64
    /// sources, labels and the prompt are `text` blocks. The system prompt
    /// does NOT live in messages here (it is the top-level `system` field).
    private func buildRequestMessages(
        images: [(data: Data, label: String)],
        userPrompt: String,
        conversationSeed: String?
    ) -> [[String: Any]] {
        var messages: [[String: Any]] = []

        // Prior turns are text-only (screenshots are never replayed).
        for historyMessage in conversationHistoryMessages {
            messages.append([
                "role": historyMessage.role,
                "content": historyMessage.content
            ])
        }

        // Mirrors the Gemini layout: each screenshot is followed by a text
        // part carrying its label, then (on a fresh history) the
        // conversation seed, then the user's prompt.
        var userContentParts: [[String: Any]] = []
        for image in images {
            userContentParts.append(contentsOf: Self.imageBlocks(for: image))
        }
        if let conversationSeed, !conversationSeed.isEmpty, conversationHistoryMessages.isEmpty {
            userContentParts.append([
                "type": "text",
                "text": conversationSeed
            ])
        }
        userContentParts.append([
            "type": "text",
            "text": userPrompt
        ])
        messages.append(["role": "user", "content": userContentParts])

        return messages
    }

    /// One screenshot → an `image` block (+ its label `text` block).
    /// Oversize captures are downscaled first (size guard above); their
    /// LABEL KEEPS THE ORIGINAL PIXEL DIMENSIONS — that string is the
    /// coordinate contract downstream ([POINT:]/[DRAW:] conversions read
    /// the capture's real dimensions), and mapping a model's visual
    /// reading onto stated dimensions is Anthropic's documented pattern
    /// for coordinate extraction. Under-budget images pass through
    /// byte-identical, with their media type sniffed from magic bytes
    /// (file attachments may be PNG; the native API validates it).
    private static func imageBlocks(for image: (data: Data, label: String)) -> [[String: Any]] {
        let mediaType: String
        let imageData: Data
        if image.data.count > maximumImageBytes, let downscaled = downscaledOversizeJPEG(image.data) {
            imageData = downscaled
            mediaType = "image/jpeg"
        } else {
            imageData = image.data
            mediaType = imageMediaType(for: image.data)
        }
        return [
            [
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": mediaType,
                    "data": imageData.base64EncodedString()
                ]
            ],
            [
                "type": "text",
                "text": image.label
            ],
        ]
    }

    /// Sniffs the wire format from magic bytes — the label says "screenshot"
    /// but attachments ride as whatever they are.
    private static func imageMediaType(for data: Data) -> String {
        guard data.count >= 4 else { return "image/jpeg" }
        let signature = [UInt8](data.prefix(12))
        if signature.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if signature.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
        if signature.count >= 12,
           signature[0] == 0x52, signature[1] == 0x49, signature[2] == 0x46, signature[3] == 0x46,
           signature[8] == 0x57, signature[9] == 0x45, signature[10] == 0x42, signature[11] == 0x50 {
            return "image/webp"
        }
        return "image/jpeg"
    }

    /// The size guard's actual work: exact-pixel redraw down to
    /// `maximumImageEdgePixels`, JPEG 0.8. NSBitmapImageRep with explicit
    /// pixel dimensions (the ElementLocationDetector pattern) bypasses
    /// NSImage's Retina-aware coordinate system, which would otherwise
    /// double the pixel count on 2x displays. Returns nil when no shrink
    /// applies (already within the edge budget) or when decode fails —
    /// the caller then sends the original and lets the chain's error
    /// handling carry a genuine rejection.
    private static func downscaledOversizeJPEG(_ data: Data) -> Data? {
        guard let sourceRep = NSBitmapImageRep(data: data) else { return nil }
        let pixelWide = sourceRep.pixelsWide
        let pixelHigh = sourceRep.pixelsHigh
        guard pixelWide > 0, pixelHigh > 0 else { return nil }
        let longestEdge = max(pixelWide, pixelHigh)
        let scale = min(1.0, CGFloat(maximumImageEdgePixels) / CGFloat(longestEdge))
        // Within the edge budget a JPEG cannot plausibly reach the byte
        // ceiling — nothing to protect, nothing to redraw.
        guard scale < 1.0 else { return nil }

        let targetWidth = Int(CGFloat(pixelWide) * scale)
        let targetHeight = Int(CGFloat(pixelHigh) * scale)
        guard targetWidth > 0, targetHeight > 0,
              let originalImage = NSImage(data: data),
              let bitmapRep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: targetWidth,
                pixelsHigh: targetHeight,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
              ) else {
            return nil
        }

        // Point size = pixel dimensions (1:1, no Retina scaling).
        bitmapRep.size = NSSize(width: targetWidth, height: targetHeight)

        NSGraphicsContext.saveGraphicsState()
        let graphicsContext = NSGraphicsContext(bitmapImageRep: bitmapRep)
        NSGraphicsContext.current = graphicsContext
        graphicsContext?.imageInterpolation = .high
        originalImage.draw(
            in: NSRect(x: 0, y: 0, width: targetWidth, height: targetHeight),
            from: NSRect(origin: .zero, size: originalImage.size),
            operation: .copy,
            fraction: 1.0
        )
        NSGraphicsContext.restoreGraphicsState()

        return bitmapRep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }

    // MARK: - Request shaping (latency)

    /// The system prompt as TWO blocks: the stable prefix carries the
    /// `cache_control` breakpoint, and everything from
    /// `CompanionManager.dynamicContextMarker` on (date, clock, timezone, the
    /// per-turn search hook) rides AFTER it, uncached. A single block that
    /// contained the minute-precision clock never matched the previous
    /// turn's prefix, so every turn paid a cache WRITE (1.25x) and the full
    /// prompt-processing time instead of a ~10x-cheaper, much faster read.
    static func systemBlocks(for systemPrompt: String) -> [[String: Any]] {
        guard let markerRange = systemPrompt.range(
            of: CompanionManager.dynamicContextMarker,
            options: .backwards
        ) else {
            return [["type": "text", "text": systemPrompt, "cache_control": ["type": "ephemeral"]]]
        }
        let stablePrefix = String(systemPrompt[..<markerRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let dynamicSuffix = String(systemPrompt[markerRange.lowerBound...])
        guard !stablePrefix.isEmpty else {
            return [["type": "text", "text": dynamicSuffix]]
        }
        return [
            ["type": "text", "text": stablePrefix, "cache_control": ["type": "ephemeral"]],
            ["type": "text", "text": dynamicSuffix]
        ]
    }

    /// Chat-path reasoning knobs. Claude Haiku 5.5 runs adaptive thinking at
    /// `medium` effort when the request says nothing — invisible thinking
    /// tokens before the first spoken word, which is most of the 3–9 s
    /// time-to-first-token brain.log measured on one-line voice replies.
    /// The fast tier answers with thinking off at `low` effort (accepted on
    /// Haiku 5.5 at low/medium/high); the smart tier keeps adaptive thinking
    /// at `medium` so hard questions still get reasoning (Sonnet 5.5 rejects
    /// `disabled`, so effort is its only lever). Probe-verified 2026-11-27.
    static func reasoningParameters(for modelID: String) -> [String: Any] {
        if modelID.contains("haiku") {
            return [
                "thinking": ["type": "disabled"],
                "output_config": ["effort": "low"]
            ]
        }
        return ["output_config": ["effort": "medium"]]
    }

    /// Opens (and keeps alive) the TLS + HTTP/2 connection to the API on
    /// key-down, so the reply request at key-up doesn't pay the handshake.
    /// A GET on /v1/models is free (no tokens) and rides the same
    /// URLSession.shared pool the streaming request uses. At most once per
    /// 20 s — URLSession keeps idle HTTP/2 connections for about a minute.
    private static var lastConnectionWarmUpAt: TimeInterval = 0
    func warmUpConnection() {
        let now = ProcessInfo.processInfo.systemUptime
        guard isConfigured, now - Self.lastConnectionWarmUpAt > 20,
              let modelsURL = URL(string: "https://api.anthropic.com/v1/models?limit=1") else { return }
        Self.lastConnectionWarmUpAt = now
        var request = URLRequest(url: modelsURL)
        request.timeoutInterval = 5
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        URLSession.shared.dataTask(with: request) { _, _, _ in }.resume()
    }

    // MARK: - Streaming

    /// One bounded same-model retry on transient server failures
    /// (500/502/503/504/529 — the Anthropic overloaded class). Retry-safe
    /// by construction: a transient status throws at the status check,
    /// before ANY delta reaches the sentence streamer, so nothing can
    /// double-speak. 429 keeps its own demote path; mid-stream errors
    /// never retry (text may already have been spoken).
    private func streamCompletion(
        modelID: String,
        systemPrompt: String,
        messages: [[String: Any]],
        tools: [[String: Any]]? = nil,
        disableToolUse: Bool = false,
        sentenceStreamer: SentenceStreamer,
        onPassStats: ((PassStats) -> Void)? = nil
    ) async throws -> PassOutput {
        do {
            return try await streamCompletionOnce(
                modelID: modelID,
                systemPrompt: systemPrompt,
                messages: messages,
                tools: tools,
                disableToolUse: disableToolUse,
                sentenceStreamer: sentenceStreamer,
                onPassStats: onPassStats
            )
        } catch TransportError.httpFailure(let statusCode, _)
            where Self.isTransientStatusCode(statusCode) {
            BrainLog.line("⚠️ Claude pass: HTTP \(statusCode) — transient, retrying once in 1.5s (\(modelID))")
            print("⚠️ Claude: transient HTTP \(statusCode) on \(modelID) — retrying once")
            try await Task.sleep(nanoseconds: 1_500_000_000)
            if Task.isCancelled { throw CancellationError() }
            return try await streamCompletionOnce(
                modelID: modelID,
                systemPrompt: systemPrompt,
                messages: messages,
                tools: tools,
                disableToolUse: disableToolUse,
                sentenceStreamer: sentenceStreamer,
                onPassStats: onPassStats
            )
        }
    }

    /// S1 — what one pass produced: its text, the tool calls it made, the
    /// stop reason, and the raw content blocks (thinking, text, tool_use in
    /// order) that must go back verbatim as the assistant turn.
    struct PassOutput {
        let text: String
        let toolUses: [ToolUse]
        let stopReason: String?
        let contentBlocks: [[String: Any]]
    }

    struct ToolUse {
        let id: String
        let name: String
        let input: [String: Any]
    }

    /// Tool rounds per chat turn before the model must answer.
    static let maximumToolRounds = 4

    /// One pass's measured numbers, handed back to the caller instead of
    /// kept on the instance: this transport outlives the turn, so any
    /// per-turn state stored on it would be shared with the next one.
    private struct PassStats {
        let modelID: String
        /// -1 when the pass produced no delta at all (a 429, a status check).
        let ttftMs: Int
        let totalMs: Int
        let promptTokens: Int?
        let completionTokens: Int?
        let completionBytes: Int
    }

    /// Transient server-side statuses worth one retry (not 429 — that one
    /// demotes, and not 4xx client errors, which would fail identically).
    private static func isTransientStatusCode(_ statusCode: Int) -> Bool {
        [500, 502, 503, 504, 529].contains(statusCode)
    }

    private func streamCompletionOnce(
        modelID: String,
        systemPrompt: String,
        messages: [[String: Any]],
        tools: [[String: Any]]? = nil,
        disableToolUse: Bool = false,
        sentenceStreamer: SentenceStreamer,
        onPassStats: ((PassStats) -> Void)? = nil
    ) async throws -> PassOutput {
        guard let endpointURL = URL(string: Self.messagesEndpoint) else {
            throw TransportError.streamError(message: "invalid Claude endpoint URL")
        }
        // Per-pass visibility — ttft (request → first text delta) is what
        // the user actually feels, and a marker round shows here as two.
        let passStartedAt = ProcessInfo.processInfo.systemUptime
        var firstDeltaAt: TimeInterval?

        // Declared before the request so the `defer` below reports on
        // EVERY exit, including a status check, a drained 429 ladder and
        // the 60 s idle timeout.
        var reportedPromptTokens: Int?
        var reportedCompletionTokens: Int?
        var reportedCacheReadTokens = 0
        var reportedCacheWriteTokens = 0
        var accumulatedReplyText = ""
        defer {
            onPassStats?(PassStats(
                modelID: modelID,
                ttftMs: firstDeltaAt.map { Int(($0 - passStartedAt) * 1000) } ?? -1,
                totalMs: Int((ProcessInfo.processInfo.systemUptime - passStartedAt) * 1000),
                promptTokens: reportedPromptTokens,
                completionTokens: reportedCompletionTokens,
                completionBytes: accumulatedReplyText.utf8.count
            ))
        }

        // Native body: `max_tokens` is REQUIRED, and the system prompt is
        // a BLOCK array so `cache_control` can mark the big static prefix
        // for prompt caching (writes 1.25×, reads ~10% — the whole reason
        // the native surface was chosen over OpenAI-compat).
        var requestBody: [String: Any] = [
            "model": modelID,
            "max_tokens": Self.maximumResponseTokens,
            "stream": true,
            "system": Self.systemBlocks(for: systemPrompt),
            "messages": messages
        ]
        for (key, value) in Self.reasoningParameters(for: modelID) {
            requestBody[key] = value
        }
        if let tools, !tools.isEmpty {
            // Tools render BEFORE the system prompt in the cache prefix, so
            // the system block's cache_control covers them too.
            requestBody["tools"] = tools
            if disableToolUse {
                requestBody["tool_choice"] = ["type": "none"]
            }
        }
        // sortedKeys: the same request always serializes to the same bytes,
        // which is what prompt caching matches on.
        guard let bodyData = try? JSONSerialization.data(withJSONObject: requestBody, options: [.sortedKeys]) else {
            throw TransportError.streamError(message: "could not encode Claude request body")
        }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.requestTimeoutInSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        request.httpBody = bodyData

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TransportError.streamError(message: "no HTTP response from Claude")
        }

        if httpResponse.statusCode != 200 {
            var bodySnippet = ""
            for try await line in bytes.lines {
                bodySnippet += line
                if bodySnippet.count > 400 { break }
            }
            if httpResponse.statusCode == 429
                || bodySnippet.lowercased().contains("rate_limit")
                || bodySnippet.lowercased().contains("rate limit") {
                throw TransportError.rateLimited
            }
            throw TransportError.httpFailure(
                statusCode: httpResponse.statusCode,
                bodySnippet: String(bodySnippet.prefix(400))
            )
        }

        // Freshness hold-back (M4.5, verbatim): deltas buffer while the
        // reply could still turn into a strict [SEARCH: ...] marker — a
        // marker must never reach the streamer (it would be spoken). The
        // moment the text diverges from the marker shape, everything
        // buffered releases and streaming continues live.
        var heldBackText = ""
        var isStreamingLive = false

        // S1 — every content block in arrival order (by stream index):
        // text, thinking (with signature), redacted_thinking, tool_use.
        var contentBlocks: [Int: [String: Any]] = [:]
        var toolInputJSON: [Int: String] = [:]
        var stopReason: String?

        // Anthropic SSE: `event:` + `data:` pairs, and every data payload
        // repeats its type — so data lines alone drive the parse (event
        // lines are skipped). There is NO [DONE] sentinel; the stream ends
        // at message_stop.
        for try await line in bytes.lines {
            if Task.isCancelled { throw CancellationError() }
            guard line.hasPrefix("data:") else { continue }

            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let payloadData = payload.data(using: .utf8),
                  let eventJSON = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
                continue
            }

            // Mid-stream error events (`event: error` → type/error keys).
            // rate_limit demotes; anything else is a stream failure — never
            // retried here, because text may already have been spoken.
            if let errorInfo = eventJSON["error"] as? [String: Any] {
                let errorType = (errorInfo["type"] as? String) ?? ""
                let errorMessage = (errorInfo["message"] as? String) ?? ""
                if errorType == "rate_limit_error"
                    || errorMessage.lowercased().contains("rate limit") {
                    throw TransportError.rateLimited
                }
                throw TransportError.streamError(message: errorMessage.isEmpty ? "unknown stream error" : errorMessage)
            }

            switch eventJSON["type"] as? String {
            case "content_block_start":
                if let index = eventJSON["index"] as? Int,
                   let block = eventJSON["content_block"] as? [String: Any] {
                    contentBlocks[index] = block
                    if block["type"] as? String == "tool_use" { toolInputJSON[index] = "" }
                }

            case "message_start":
                // Input accounting arrives up front: the billed prompt size
                // is input + cache writes + cache reads (the cache columns
                // are real tokens the model consumed this turn).
                if let message = eventJSON["message"] as? [String: Any],
                   let usage = message["usage"] as? [String: Any] {
                    let inputTokens = (usage["input_tokens"] as? Int) ?? 0
                    let cacheWriteTokens = (usage["cache_creation_input_tokens"] as? Int) ?? 0
                    let cacheReadTokens = (usage["cache_read_input_tokens"] as? Int) ?? 0
                    reportedPromptTokens = inputTokens + cacheWriteTokens + cacheReadTokens
                    reportedCacheReadTokens = cacheReadTokens
                    reportedCacheWriteTokens = cacheWriteTokens
                }

            case "content_block_delta":
                guard let delta = eventJSON["delta"] as? [String: Any] else { continue }
                let blockIndex = eventJSON["index"] as? Int ?? -1
                switch delta["type"] as? String {
                case "input_json_delta":
                    toolInputJSON[blockIndex, default: ""] += (delta["partial_json"] as? String) ?? ""
                    continue
                case "thinking_delta":
                    var block = contentBlocks[blockIndex] ?? ["type": "thinking", "thinking": ""]
                    block["thinking"] = ((block["thinking"] as? String) ?? "") + ((delta["thinking"] as? String) ?? "")
                    contentBlocks[blockIndex] = block
                    continue
                case "signature_delta":
                    var block = contentBlocks[blockIndex] ?? ["type": "thinking", "thinking": ""]
                    block["signature"] = ((block["signature"] as? String) ?? "") + ((delta["signature"] as? String) ?? "")
                    contentBlocks[blockIndex] = block
                    continue
                default:
                    break
                }
                // text_delta from here on.
                guard (delta["type"] as? String) == "text_delta",
                      let deltaText = delta["text"] as? String,
                      !deltaText.isEmpty else {
                    continue
                }
                if var block = contentBlocks[blockIndex] {
                    block["text"] = ((block["text"] as? String) ?? "") + deltaText
                    contentBlocks[blockIndex] = block
                }

                accumulatedReplyText += deltaText
                if firstDeltaAt == nil {
                    firstDeltaAt = ProcessInfo.processInfo.systemUptime
                }

                if !isStreamingLive {
                    heldBackText += deltaText
                    let trimmedHeldText = heldBackText.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Whitespace-only so far — a marker reply may open with
                    // newlines; keep holding.
                    if trimmedHeldText.isEmpty { continue }
                    let loweredHeldText = trimmedHeldText.lowercased()
                    let couldStillBecomeMarker = "[search: ".hasPrefix(loweredHeldText)
                        || loweredHeldText.hasPrefix("[search:")
                    if couldStillBecomeMarker { continue }
                    // Diverged — this is real content: release the buffer.
                    isStreamingLive = true
                    sentenceStreamer.appendDelta(heldBackText)
                    heldBackText = ""
                    continue
                }

                sentenceStreamer.appendDelta(deltaText)

            case "message_delta":
                // Output accounting arrives with the stop reason.
                if let delta = eventJSON["delta"] as? [String: Any],
                   let reason = delta["stop_reason"] as? String {
                    stopReason = reason
                }
                if let usage = eventJSON["usage"] as? [String: Any],
                   let outputTokens = usage["output_tokens"] as? Int {
                    reportedCompletionTokens = outputTokens
                }

            default:
                // content_block_start / content_block_stop / ping /
                // message_stop — nothing to do.
                break
            }
        }

        // Finish the tool_use blocks: their input arrived as JSON fragments.
        var toolUses: [ToolUse] = []
        for index in contentBlocks.keys.sorted() {
            guard var block = contentBlocks[index], block["type"] as? String == "tool_use" else { continue }
            let rawJSON = toolInputJSON[index] ?? ""
            let input = (rawJSON.isEmpty ? [:] : (try? JSONSerialization.jsonObject(with: Data(rawJSON.utf8)) as? [String: Any])) ?? [:]
            block["input"] = input
            contentBlocks[index] = block
            if let id = block["id"] as? String, let name = block["name"] as? String {
                toolUses.append(ToolUse(id: id, name: name, input: input))
            }
        }
        let orderedBlocks = contentBlocks.keys.sorted().compactMap { index -> [String: Any]? in
            guard let block = contentBlocks[index] else { return nil }
            // An empty text block is rejected when sent back.
            if block["type"] as? String == "text", ((block["text"] as? String) ?? "").isEmpty { return nil }
            return block
        }

        guard !accumulatedReplyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !toolUses.isEmpty else {
            throw TransportError.emptyReply
        }

        // Whole reply held back: a strict marker stays silent (the search
        // round owns it); anything else that merely shared the marker's
        // opening gets released so no content is swallowed.
        if !isStreamingLive,
           Self.extractStrictSearchMarker(from: accumulatedReplyText) == nil {
            sentenceStreamer.appendDelta(heldBackText)
        }
        let passTTFTMilliseconds = firstDeltaAt.map { Int(($0 - passStartedAt) * 1000) } ?? -1
        let passTotalMilliseconds = Int((ProcessInfo.processInfo.systemUptime - passStartedAt) * 1000)
        print(String(
            format: "⏱ Claude pass: ttft=%dms total=%dms",
            passTTFTMilliseconds,
            passTotalMilliseconds
        ))
        BrainLog.line(String(
            format: "claude pass: model=%@ ttft=%dms total=%dms cache_read=%d cache_write=%d",
            modelID,
            passTTFTMilliseconds,
            passTotalMilliseconds,
            reportedCacheReadTokens,
            reportedCacheWriteTokens
        ))
        return PassOutput(
            text: accumulatedReplyText,
            toolUses: toolUses,
            stopReason: stopReason,
            contentBlocks: orderedBlocks
        )
    }

    // MARK: - Conversation history

    /// Appends a successful exchange under the ACTIVE conversation's key.
    /// Caps: 60 messages AND 14 KB encoded — oldest pairs drop first (the
    /// store is always pairs, so trimming by two keeps roles aligned).
    func rememberExchange(userTurnText: String, replyText: String) {
        conversationHistoryMessages.append(ConversationHistoryMessage(role: "user", content: userTurnText))
        conversationHistoryMessages.append(ConversationHistoryMessage(role: "assistant", content: replyText))

        while conversationHistoryMessages.count > Self.maximumHistoryMessageCount {
            conversationHistoryMessages.removeFirst(2)
        }
        while conversationHistoryMessages.count > 2,
              Self.encodedByteCount(of: conversationHistoryMessages) > Self.maximumHistoryByteCount {
            conversationHistoryMessages.removeFirst(2)
        }
        persistHistory()
    }

    private static func encodedByteCount(of history: [ConversationHistoryMessage]) -> Int {
        (try? JSONEncoder().encode(history))?.count ?? 0
    }

    /// Read side shaped for the offline rung (`OllamaBrainTransport` takes
    /// plain user/assistant pairs). The store is a flat list of alternating
    /// roles, so it walks two at a time and skips anything that doesn't
    /// pair up cleanly.
    func historyPairs() -> [(userPlaceholder: String, assistantResponse: String)] {
        var pairs: [(userPlaceholder: String, assistantResponse: String)] = []
        var index = 0
        while index + 1 < conversationHistoryMessages.count {
            let userMessage = conversationHistoryMessages[index]
            let assistantMessage = conversationHistoryMessages[index + 1]
            if userMessage.role == "user", assistantMessage.role == "assistant" {
                pairs.append((
                    userPlaceholder: userMessage.content,
                    assistantResponse: assistantMessage.content
                ))
            }
            index += 2
        }
        return pairs
    }

    private func persistHistory() {
        // No storage key = fresh chat: keep this turn's memory in place but
        // persist nothing — a fresh chat must never resurrect old context.
        guard let historyStorageKey else { return }
        guard let encodedHistory = try? JSONEncoder().encode(conversationHistoryMessages) else { return }
        UserDefaults.standard.set(encodedHistory, forKey: historyStorageKey)
    }

    private static func loadPersistedHistory(forKey key: String) -> [ConversationHistoryMessage] {
        guard let encodedHistory = UserDefaults.standard.data(forKey: key),
              var decodedHistory = try? JSONDecoder().decode([ConversationHistoryMessage].self, from: encodedHistory) else {
            return []
        }
        // A crash could have left an unpaired tail — drop it so pairs stay aligned.
        if decodedHistory.count % 2 != 0 {
            decodedHistory.removeLast()
        }
        // The byte budget also applies at load, so an oversized blob written
        // by an older build is trimmed on launch, not next exchange.
        while decodedHistory.count > 2,
              encodedByteCount(of: decodedHistory) > maximumHistoryByteCount {
            decodedHistory.removeFirst(2)
        }
        return decodedHistory
    }

    /// Swaps the in-memory brain history between conversations. nil = fresh
    /// chat: empty context, no storage key. The caller creates a
    /// conversation before its first turn, so rememberExchange always finds
    /// a live key once a turn is running (M8).
    func activateBrainHistory(for conversationID: UUID?) {
        guard let conversationID else {
            historyStorageKey = nil
            conversationHistoryMessages = []
            return
        }
        let key = Self.historyKey(for: conversationID)
        historyStorageKey = key
        conversationHistoryMessages = Self.loadPersistedHistory(forKey: key)
    }

    // MARK: - Key loading

    // Internal (not private): the agent tool loop (C2) will load the same
    // key from the same two locations — one loader, never logged.
    static func loadAPIKey() -> String {
        let keyFileURL = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(keyDirectoryName)
            .appendingPathComponent(keyFileName)

        if let keyFileURL,
           let rawKeyFromFile = try? String(contentsOf: keyFileURL, encoding: .utf8) {
            let trimmedKeyFromFile = rawKeyFromFile.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKeyFromFile.isEmpty {
                return trimmedKeyFromFile
            }
        }

        if let rawKeyFromDefaults = UserDefaults.standard.string(forKey: apiKeyUserDefaultsKey) {
            let trimmedKeyFromDefaults = rawKeyFromDefaults.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKeyFromDefaults.isEmpty {
                return trimmedKeyFromDefaults
            }
        }

        return ""
    }

    static func modelID(for semanticModelChoice: String) -> String {
        modelIDBySemanticChoice[semanticModelChoice] ?? modelIDBySemanticChoice["fast"] ?? fallbackModelID
    }
}
