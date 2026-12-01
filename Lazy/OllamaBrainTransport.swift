//
//  OllamaBrainTransport.swift
//  Lazy
//
//  M9 — the offline brain rung: streams replies from a LOCAL Ollama server
//  (127.0.0.1:11434) when the network is down (fast path, before the cloud
//  links — they can only burn timeout budget) or when every cloud link has
//  already failed (final rung, before the honest spoken failure line).
//
//  Screenshots DO ride along: the default model (qwen3.5:9b) carries a
//  vision encoder, so the turn's screenshot is downscaled to 640x360 and
//  attached to the user message. The appended offline note therefore tells
//  the model what it HAS (a low-res view of the screen) and what it
//  doesn't (internet), so it can't fake either (M7 truthfulness rule
//  carries the rest). Conversation context comes in as the same history
//  pairs the worker link gets, so M8 per-conversation memory keeps working
//  offline.
//
//  $0 forever: Ollama is free + local; no new credential (exactly two, as
//  locked). CPU-only inference on this machine — Ollama reports
//  total_vram=0 B (macOS GPU accel routes through MLX, Apple-Silicon only),
//  so generation speed = RAM bandwidth / model size: measured 11.1 tok/s on
//  the 3B, 3.8 tok/s on this 9B, 1.2 tok/s on the 27B. num_predict is
//  therefore capped low so a reply can never pin the CPU unboundedly.
//

import AppKit
import Foundation

final class OllamaBrainTransport {
    static let endpoint = "http://127.0.0.1:11434/api/chat"
    static let tagsEndpoint = "http://127.0.0.1:11434/api/tags"

    /// User-overridable model (`defaults write com.yourcompany.leanring-buddy
    /// clickyOllamaModel -string 'qwen3.5:9b'`); when the configured model
    /// isn't pulled we prefer `defaultModelID`, else the SMALLEST installed
    /// model — never blindly `installedModelNames[0]`, which on this machine
    /// is `qwen3.5:27b` (17.5 GB → 1.2 tok/s → a ~140s reply).
    static let modelDefaultsKey = "clickyOllamaModel"
    static let defaultModelID = "qwen3.5:9b"

    /// CPU-only cap that bounds generation time. Measured on this machine at
    /// 3.8 tokens/s (9B, Q4, CPU-only), 160 tokens was a ~42s worst-case
    /// silence before the reply finished. 70 tokens is roughly 50 words —
    /// two or three short sentences at the persona's short default — and
    /// caps generation at ~18s. Depth is what the ONLINE brain is for; the
    /// offline one trades it for a reply you actually hear.
    private static let maximumResponseTokens = 70

    /// Time-to-first-byte allowance: covers the one-time model load from
    /// disk (a few seconds on first use) before tokens start streaming.
    /// Once streaming, tokens arrive every ~100ms so the idle timer never
    /// trips mid-generation.
    private static let requestTimeoutInSeconds: TimeInterval = 120

    enum TransportError: Error, LocalizedError {
        case notReachable
        case httpFailure(statusCode: Int, bodySnippet: String)
        case streamError(message: String)

        var errorDescription: String? {
            switch self {
            case .notReachable:
                return "local Ollama server is not reachable"
            case .httpFailure(let statusCode, let bodySnippet):
                return "Ollama HTTP \(statusCode): \(bodySnippet)"
            case .streamError(let message):
                return "Ollama stream error: \(message)"
            }
        }
    }

    // MARK: - Reachability + model resolution

    /// One GET /api/tags answers both questions: is the server up, and
    /// which model should we use. Localhost call — sub-millisecond when
    /// running, instant connection-refused when not. No caching: the
    /// answers must reflect reality every turn (user may start/stop
    /// Ollama or pull a new model between turns).
    private func resolveModel() async throws -> String {
        guard let tagsURL = URL(string: Self.tagsEndpoint) else {
            throw TransportError.notReachable
        }
        var request = URLRequest(url: tagsURL)
        request.timeoutInterval = 3

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw TransportError.notReachable
        }
        guard let tagsJSON = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = tagsJSON["models"] as? [[String: Any]], !models.isEmpty else {
            // Server up but nothing pulled — nothing can answer.
            throw TransportError.notReachable
        }
        let installedModelNames = models.compactMap { $0["name"] as? String }
        let configuredModel = UserDefaults.standard.string(forKey: Self.modelDefaultsKey)
            ?? Self.defaultModelID
        if installedModelNames.contains(configuredModel) {
            return configuredModel
        }
        // Configured model not pulled — prefer the default (the small, fast
        // one), else the SMALLEST installed model. Never blindly
        // `installedModelNames[0]`: on this machine that is qwen3.5:27b
        // (17.5 GB → 1.2 tok/s → a ~140s offline reply). Every substitution
        // is logged so a surprise swap is visible in brain.log.
        if installedModelNames.contains(Self.defaultModelID) {
            BrainLog.line("ollama: model '\(configuredModel)' not installed — using '\(Self.defaultModelID)'")
            print("🦙 Ollama: model '\(configuredModel)' not installed — using '\(Self.defaultModelID)'")
            return Self.defaultModelID
        }
        let smallest = models.min { lhs, rhs in
            ((lhs["size"] as? NSNumber)?.int64Value ?? .max)
                < ((rhs["size"] as? NSNumber)?.int64Value ?? .max)
        }
        let fallbackName = (smallest?["name"] as? String) ?? installedModelNames[0]
        BrainLog.line("ollama: model '\(configuredModel)' not installed — using smallest installed '\(fallbackName)'")
        print("🦙 Ollama: model '\(configuredModel)' not installed — using smallest installed '\(fallbackName)'")
        return fallbackName
    }

    /// Cheap probe for UI/launch status ("Offline brain · model · ready").
    func isReachable() async -> Bool {
        (try? await resolveModel()) != nil
    }

    // MARK: - Pre-warm (M9.1)

    /// Loads the model into memory the moment the network drops, so the
    /// first offline question pays generation only, not the cold load too
    /// (measured on this machine: 5.4s of a 7.0s 8-token reply was the load
    /// on the old 3B; the default 9B is ~6.6 GB, so budget ~20s here — still
    /// inside the 120s request timeout, and it runs on `route lost`, not
    /// mid-turn). Deliberately a 1-token `/api/generate` — cheaper than a
    /// chat turn and enough to pull the weights in. `keep_alive` matches the
    /// turn path exactly, so the warmed model is the one the real question
    /// gets; RAM is released 5 min after the last use either way.
    func prewarm() async {
        let startedAt = ProcessInfo.processInfo.systemUptime
        func elapsedDescription() -> String {
            String(format: "%.1f", ProcessInfo.processInfo.systemUptime - startedAt)
        }

        do {
            let modelID = try await resolveModel()
            guard let endpointURL = URL(string: Self.endpoint) else {
                throw TransportError.notReachable
            }

            let requestBody: [String: Any] = [
                "model": modelID,
                "prompt": "hi",
                "stream": false,
                "keep_alive": "5m",
                "options": ["num_predict": 1]
            ]
            guard let bodyData = try? JSONSerialization.data(withJSONObject: requestBody) else {
                throw TransportError.streamError(message: "could not encode Ollama pre-warm body")
            }

            var request = URLRequest(url: endpointURL)
            request.httpMethod = "POST"
            request.timeoutInterval = Self.requestTimeoutInSeconds
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = bodyData

            let (_, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                throw TransportError.notReachable
            }

            let line = "ollama: pre-warm ready in \(elapsedDescription())s — model=\(modelID)"
            print("🦙 \(line)")
            BrainLog.line(line)
        } catch {
            let line = "ollama: pre-warm FAILED in \(elapsedDescription())s — \(error)"
            print("⚠️ \(line)")
            BrainLog.line(line)
        }
    }

    // MARK: - Vision

    /// Target size for an offline-brain screenshot: 640x360 (16:9-ish crop
    /// of the capture). Small enough that the CLIP encoder's vision tokens
    /// cost seconds rather than minutes on this CPU-only box, large enough
    /// for layout, window titles and large text.
    private static let visionTargetWidth = 640
    private static let visionTargetHeight = 360

    /// Downscales screenshot data for the offline brain's vision encoder.
    ///
    /// **Critical Retina fix** (same reasoning as
    /// `ElementLocationDetector.resizeScreenshotForComputerUse`): uses
    /// `NSBitmapImageRep` directly instead of `NSImage.lockFocus()`. On a
    /// 2x Retina display lockFocus builds a bitmap at 2x the declared size,
    /// which would silently double the pixel count — and the vision cost
    /// with it — while the model believes it was sent 640x360.
    private static func downscaleForVision(_ originalImageData: Data) -> Data? {
        guard let originalImage = NSImage(data: originalImageData) else { return nil }

        guard let bitmapRep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: visionTargetWidth,
            pixelsHigh: visionTargetHeight,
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

        // 1:1 point-to-pixel, so no Retina scaling can creep back in.
        bitmapRep.size = NSSize(width: visionTargetWidth, height: visionTargetHeight)

        NSGraphicsContext.saveGraphicsState()
        let graphicsContext = NSGraphicsContext(bitmapImageRep: bitmapRep)
        NSGraphicsContext.current = graphicsContext
        graphicsContext?.imageInterpolation = .high
        originalImage.draw(
            in: NSRect(x: 0, y: 0, width: visionTargetWidth, height: visionTargetHeight),
            from: NSRect(origin: .zero, size: originalImage.size),
            operation: .copy,
            fraction: 1.0
        )
        NSGraphicsContext.restoreGraphicsState()

        // JPEG — Ollama's vision encoder accepts raw base64 of any image
        // format it can decode; JPEG keeps the request body small.
        return bitmapRep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }

    // MARK: - Streaming chat turn

    /// Same shape as `ClaudeBrainTransport.analyzeScreenshots` so the chain
    /// wiring reads uniformly. The turn's screenshot is NOT ignored: it is
    /// downscaled to 640x360 and attached to the user message as an Ollama
    /// `images` array of raw base64 (no `data:` prefix — OpenAI-style
    /// `image_url` content parts make Ollama's /api/chat answer HTTP 400).
    func analyzeScreenshots(
        images: [(data: Data, label: String)],
        systemPrompt: String,
        userPrompt: String,
        queryClass: String = "general",
        queryExcerpt: String? = nil,
        conversationHistoryPairs: [(userPlaceholder: String, assistantResponse: String)],
        onSentenceReady: ((String) -> Void)? = nil,
        onDelta: ((String) -> Void)? = nil
    ) async throws -> StreamedReply {
        let modelID = try await resolveModel()

        guard let endpointURL = URL(string: Self.endpoint) else {
            throw TransportError.streamError(message: "invalid Ollama endpoint URL")
        }

        // Vision: downscale the capture to 640x360 — the cheapest size that
        // still shows layout, window titles and large text. Vision cost
        // scales with pixel count and this box is CPU-bound (3.8 tok/s), so
        // a full-res 3072x1920 capture would add tens of seconds for detail
        // a 70-token reply can't use anyway.
        //
        // Only a real SCREEN capture counts: attached image files carry the
        // "Attached image file:" label, and calling one of those "your
        // screen" in the prompt would be a lie the model can't check.
        let screenCapture = images.first { !$0.label.hasPrefix("Attached image file:") }
        var attachedImageBase64: String?
        if let screenCapture,
           let resized = Self.downscaleForVision(screenCapture.data) {
            attachedImageBase64 = resized.base64EncodedString()
        }

        // Offline honesty line rides on the SAME system prompt the persona
        // already lives in — the model is told exactly what it has (a
        // low-res screenshot) and what it doesn't (internet), instead of
        // being left to assume both. Saying "you have no screen" while
        // holding an image makes the model apologise for blindness.
        let screenLine = attachedImageBase64 == nil
            ? "You also have NO screen input this turn — never claim you looked at anything on screen."
            : "A downscaled 640x360 screenshot of the user's screen IS attached to this "
                + "message. Small text in it may be illegible — say so plainly rather "
                + "than guessing. Never claim you looked at anything else on screen."
        let offlineSystemPrompt = systemPrompt + """

        Offline mode: you are running locally on the user's Mac with NO
        internet access. \(screenLine) Never claim you searched or
        checked anything online. If a question needs current information,
        say plainly that you couldn't verify it right now. Keep the same
        short, warm style.
        """

        var messages: [[String: Any]] = [
            ["role": "system", "content": offlineSystemPrompt]
        ]
        // M8 memory: the same per-conversation pairs the worker link gets.
        for pair in conversationHistoryPairs {
            messages.append(["role": "user", "content": pair.userPlaceholder])
            messages.append(["role": "assistant", "content": pair.assistantResponse])
        }
        var userTurn: [String: Any] = ["role": "user", "content": userPrompt]
        if let attachedImageBase64 {
            userTurn["images"] = [attachedImageBase64]
        }
        messages.append(userTurn)

        let requestBody: [String: Any] = [
            "model": modelID,
            "messages": messages,
            "stream": true,
            "keep_alive": "5m",
            "options": [
                "num_predict": Self.maximumResponseTokens
            ]
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: requestBody) else {
            throw TransportError.streamError(message: "could not encode Ollama request body")
        }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.requestTimeoutInSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = bodyData

        let sentenceStreamer = SentenceStreamer(
            onSentenceReady: onSentenceReady,
            onDelta: onDelta
        )

        let visionNote = attachedImageBase64 == nil ? "vision=none" : "vision=640x360"
        print("🦙 Ollama: model=\(modelID), \(visionNote), history=\(conversationHistoryPairs.count) exchanges")
        BrainLog.line("ollama: model=\(modelID), \(visionNote), history=\(conversationHistoryPairs.count) exchanges")

        let turnStartedAt = ProcessInfo.processInfo.systemUptime
        var firstTokenAt: TimeInterval?

        // M13 — the offline route's real cost, measured from before the
        // request so a cold model load or a connection that never comes back
        // is inside the window. The `defer` records on EVERY exit, and the
        // ledger reads whole-Mac busy CPU rather than Clicky's own: the
        // inference runs in the *ollama* daemon, so a self-only reading would
        // report this route as free.
        var accumulatedReplyText = ""
        var ledgerPromptTokens: Int?
        var ledgerCompletionTokens: Int?
        var ledgerServerComputeMs: Int?
        let efficiencyWindow = EfficiencyLedger.begin()
        defer {
            EfficiencyLedger.record(
                route: "Ollama",
                model: modelID,
                window: efficiencyWindow,
                replyText: accumulatedReplyText.isEmpty ? nil : accumulatedReplyText,
                ttftMs: firstTokenAt.map { Int(($0 - turnStartedAt) * 1000) },
                promptTokens: ledgerPromptTokens,
                completionTokens: ledgerCompletionTokens,
                serverComputeMs: ledgerServerComputeMs,
                cloudCalls: 0,
                searchRounds: 0,
                queryClass: queryClass,
                queryExcerpt: queryExcerpt
            )
        }

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TransportError.notReachable
        }
        if httpResponse.statusCode != 200 {
            var bodySnippet = ""
            for try await line in bytes.lines {
                bodySnippet += line
                if bodySnippet.count > 300 { break }
            }
            throw TransportError.httpFailure(
                statusCode: httpResponse.statusCode,
                bodySnippet: String(bodySnippet.prefix(300))
            )
        }

        // NDJSON: one JSON object per line. `message.content` carries the
        // token delta; `done` marks the final frame; an `error` key can
        // appear mid-stream (model unloaded, malformed request).
        // (`accumulatedReplyText` is declared with the M13 ledger block above
        // so the turn's `defer` can see it on every exit.)
        for try await line in bytes.lines {
            if Task.isCancelled { throw CancellationError() }
            guard !line.isEmpty,
                  let lineData = line.data(using: .utf8),
                  let chunkJSON = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }
            if let errorMessage = chunkJSON["error"] as? String, !errorMessage.isEmpty {
                throw TransportError.streamError(message: errorMessage)
            }
            if let message = chunkJSON["message"] as? [String: Any],
               let deltaText = message["content"] as? String,
               !deltaText.isEmpty {
                if firstTokenAt == nil {
                    firstTokenAt = ProcessInfo.processInfo.systemUptime
                    LazyLatency.mark("ollama-first-token")
                }
                accumulatedReplyText += deltaText
                sentenceStreamer.appendDelta(deltaText)
            }
            if (chunkJSON["done"] as? Bool) == true {
                // M13 — Ollama reports its own numbers on the final frame, so
                // the offline route gets exact tokens and exact server-side
                // compute time for free (no extra request). `eval_count` /
                // `prompt_eval_count` are always present; the durations are
                // wall time at unknown parallelism, so they are recorded for
                // the card and never used to derive joules.
                if let evalCount = chunkJSON["eval_count"] as? Int {
                    ledgerCompletionTokens = evalCount
                }
                if let promptEvalCount = chunkJSON["prompt_eval_count"] as? Int {
                    ledgerPromptTokens = promptEvalCount
                }
                let promptEvalNanoseconds = (chunkJSON["prompt_eval_duration"] as? Int) ?? 0
                let evalNanoseconds = (chunkJSON["eval_duration"] as? Int) ?? 0
                ledgerServerComputeMs = (promptEvalNanoseconds + evalNanoseconds) / 1_000_000
                break
            }
        }

        let totalSeconds = ProcessInfo.processInfo.systemUptime - turnStartedAt
        let ttftMilliseconds = firstTokenAt.map {
            Int(($0 - turnStartedAt) * 1000)
        } ?? Int(totalSeconds * 1000)
        print("⏱ Ollama: ttft=\(ttftMilliseconds)ms total=\(String(format: "%.1f", totalSeconds))s — model=\(modelID)")
        BrainLog.line("ollama: ttft=\(ttftMilliseconds)ms total=\(String(format: "%.1f", totalSeconds))s — model=\(modelID)")

        guard !accumulatedReplyText.isEmpty else {
            throw TransportError.streamError(message: "empty reply from \(modelID)")
        }

        return StreamedReply(
            fullReplyText: accumulatedReplyText,
            alreadySpokenReplyPrefix: sentenceStreamer.alreadySpokenReplyPrefix
        )
    }
}
