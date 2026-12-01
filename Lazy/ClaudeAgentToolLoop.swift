//
//  ClaudeAgentToolLoop.swift
//  Clicky
//
//  C2 — [AGENT:] AND [GUI:] runs executed DIRECTLY against Claude's native
//  Messages API (tool use) with local tool execution: bash/read/write/edit
//  run on this machine, plus the unified UI tools (osascript, screenshot
//  with AX badges, ui click/type/key/hotkey/scroll, wait) dispatched to the
//  CompanionManager handler on the main actor. Caps come from the caller
//  (M5: 30 tool calls / 300 s) and there are no executor blocks — full
//  unblock is a locked M5 decision (sudo simply fails because nothing can
//  prompt for a password).
//
//  The only run brain (the opencode serve fallback and the legacy click
//  loop it drove were removed). `run()` returning nil means "no run":
//  no key, or the direct path failed BEFORE any tool executed — the caller
//  turns that into an honest outcome line. Once a valid assistant message arrives the direct
//  path owns the run — later failures become an outcome, never a silent
//  re-run (side effects must not double-execute). Same return-nil contract
//  as the Gemini loop this replaced; the executors and the progress-detail
//  helper were copied verbatim from it, which is why C4 deleted
//  `GeminiAgentToolLoop.swift` without touching this file.
//
//  Wire-shape differences vs the OpenAI-compatible loop (native surface,
//  same behavior):
//    • system prompt rides OUTSIDE `messages` as a block array with
//      `cache_control` (every round re-reads it at ~10% of write cost),
//    • `max_tokens` is required by the API,
//    • tools are `{name, description, input_schema}` (no function wrapper),
//    • assistant turns echo their raw content blocks (text + tool_use),
//    • all of a round's results ride in ONE user message of `tool_result`
//      blocks, and a screenshot's JPEG attaches INSIDE its own tool_result
//      as an image block — no separate image message needed,
//    • one JSON response per round (no SSE, no [DONE]).
//

import Foundation

enum ClaudeAgentToolLoop {

    /// Tool result a UI handler returns: the text result plus, for the
    /// screenshot tool, the grounded JPEG the loop attaches to that
    /// tool_result as an image block.
    typealias UIHandlerResult = (text: String, imageData: Data?)

    /// Tools whose execution needs CompanionManager instance state (screen
    /// capture, AX index, input posting) — routed to the injected main-actor
    /// handler instead of the detached sync executor.
    private static let uiHandlerToolNames: Set<String> = ["osascript", "screenshot", "ui", "wait", "ask_user"]

    /// Native API requires `max_tokens`; 16384 is the C1 probe-verified
    /// ceiling on BOTH tier models. You pay for generated tokens, not the
    /// cap — the headroom costs nothing when a round answers short.
    private static let maximumResponseTokens = 16384

    /// One non-streaming round's timeout (Gemini-loop parity): the caps
    /// check outside owns the run's wall clock; this only bounds a single
    /// wedged request.
    private static let requestTimeoutInSeconds: TimeInterval = 120

    // MARK: - Errors

    private enum ToolLoopError: LocalizedError {
        case rateLimited
        case httpFailure(statusCode: Int, bodySnippet: String)
        case invalidResponse
        case noMessage

        var errorDescription: String? {
            switch self {
            case .rateLimited:
                return "Claude rate-limited (429)"
            case .httpFailure(let statusCode, let bodySnippet):
                return "Claude HTTP \(statusCode): \(bodySnippet)"
            case .invalidResponse:
                return "Claude returned a non-JSON response"
            case .noMessage:
                return "Claude returned no assistant content"
            }
        }
    }

    // MARK: - Tool definitions (Claude input_schema shape)

    /// The M5 unified 8-tool set — descriptions verbatim from the Gemini
    /// loop (tool behavior is provider-agnostic); only the envelope changed.
    private static let toolDefinitions: [[String: Any]] = [
        [
            "name": "bash",
            "description": "Run a shell command in the user's home directory; returns combined stdout+stderr and the exit code (30s cap). sudo cannot prompt for a password here, so it just fails — use user-level commands.",
            "input_schema": [
                "type": "object",
                "properties": ["command": ["type": "string"]],
                "required": ["command"]
            ]
        ],
        [
            "name": "read",
            "description": "Read a UTF-8 text file and return its contents (large files are truncated).",
            "input_schema": [
                "type": "object",
                "properties": ["path": ["type": "string"]],
                "required": ["path"]
            ]
        ],
        [
            "name": "write",
            "description": "Create or overwrite a UTF-8 text file; parent folders are created as needed.",
            "input_schema": [
                "type": "object",
                "properties": [
                    "path": ["type": "string"],
                    "content": ["type": "string"]
                ],
                "required": ["path", "content"]
            ]
        ],
        [
            "name": "edit",
            "description": "Replace old_string with new_string in a file. old_string must occur exactly once — read the file first if unsure.",
            "input_schema": [
                "type": "object",
                "properties": [
                    "path": ["type": "string"],
                    "old_string": ["type": "string"],
                    "new_string": ["type": "string"]
                ],
                "required": ["path", "old_string", "new_string"]
            ]
        ],
        [
            "name": "osascript",
            "description": "Run one AppleScript via osascript and return its stdout (30s cap). Use to control apps — Finder, System Events, Spotify, Music, Safari, …",
            "input_schema": [
                "type": "object",
                "properties": ["script": ["type": "string"]],
                "required": ["script"]
            ]
        ],
        [
            "name": "screenshot",
            "description": "Capture the current screen (the screen under the cursor) with amber numbered badges burned onto clickable elements. Returns the pixel dimensions plus a legend mapping each badge index to a label and pixel coordinates. Call this before any ui action; badge indices refresh with every screenshot.",
            "input_schema": [
                "type": "object",
                "properties": [:]
            ]
        ],
        [
            "name": "ui",
            "description": "Perform one UI action in the frontmost app with synthetic input. Coordinates are screenshot pixels from your latest screenshot (origin top-left). Prefer click_element with a badge index when a legend entry matches — it works even on background windows.",
            "input_schema": [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["click", "click_element", "type", "key", "hotkey", "scroll"]
                    ],
                    "x": ["type": "integer", "description": "click: pixel x"],
                    "y": ["type": "integer", "description": "click: pixel y"],
                    "element": ["type": "integer", "description": "click_element: badge index from the latest screenshot legend"],
                    "text": ["type": "string", "description": "type: text to type at the focused field"],
                    "key": ["type": "string", "description": "key: single key name (return, tab, escape, space, delete, arrowup, arrowdown, arrowleft, arrowright, home, end, pageup, pagedown)"],
                    "keys": ["type": "array", "items": ["type": "string"], "description": "hotkey: modifier+key names, e.g. [\"cmd\",\"s\"]"],
                    "dx": ["type": "integer", "description": "scroll: horizontal delta"],
                    "dy": ["type": "integer", "description": "scroll: vertical delta, positive scrolls down"]
                ],
                "required": ["action"]
            ]
        ],
        [
            "name": "ask_user",
            "description": "Ask the user ONE short question and wait for their answer. Use it only when the task truly cannot continue without something only they know (which account, which file, a choice between real options) or right before an irreversible step they did not clearly ask for. Never ask permission for what they already asked you to do, and never ask more than you need. Returns their answer, or a note that they did not answer in time.",
            "input_schema": [
                "type": "object",
                "properties": ["question": ["type": "string", "description": "one short, specific question, written to be read aloud"]],
                "required": ["question"]
            ]
        ],
        [
            "name": "wait",
            "description": "Pause so the UI can settle (windows animate, fields take focus) before your next screenshot or action. 0.5–2s is typical; max 10s.",
            "input_schema": [
                "type": "object",
                "properties": ["seconds": ["type": "number"]],
                "required": ["seconds"]
            ]
        ]
    ]

    // MARK: - Runner

    /// Runs one [AGENT:] / [GUI:] goal through the direct Claude tool loop.
    /// Returns nil = skip/fall-through (no key, or the direct path failed
    /// before any tool ran). UI tools go to `uiToolHandler` on the main
    /// actor; file/shell tools run on the detached sync executor.
    static func run(
        goal: String,
        systemPrompt: String,
        semanticModelChoice: String,
        maximumToolCallCount: Int,
        maximumDurationInSeconds: TimeInterval,
        uiToolHandler: (@MainActor (String, String) async -> UIHandlerResult)? = nil,
        onToolProgress: @escaping (String) -> Void
    ) async throws -> AgentRunOutcome? {
        let apiKey = ClaudeBrainTransport.loadAPIKey()
        guard !apiKey.isEmpty else { return nil }

        var activeModelID = ClaudeBrainTransport.modelID(for: semanticModelChoice)
        let fastModelID = ClaudeBrainTransport.modelID(for: "fast")
        var didDemoteModel = false
        // No `system` role in Messages — the prompt rides as a cacheable
        // block array OUTSIDE `messages`, so the conversation starts at the
        // task itself (the Gemini loop's system-role entry has no native
        // equivalent and would be rejected).
        var requestMessages: [[String: Any]] = [
            ["role": "user", "content": "Task: \(goal). Begin now. When the task is complete, reply with one short sentence summarizing what you did."]
        ]
        var executedToolCallCount = 0
        var didCommitToDirectPath = false
        let runStartDate = Date()
        // Time spent waiting on the user (ask_user) doesn't count against the
        // run's duration cap — the agent isn't working while it waits.
        var secondsWaitingOnUser: TimeInterval = 0
        func workingSeconds() -> TimeInterval {
            Date().timeIntervalSince(runStartDate) - secondsWaitingOnUser
        }
        print("🧠 Claude agent direct: tool loop starting (model=\(activeModelID), goal=\(goal.prefix(120)))")
        BrainLog.line("claude loop: starting on \(activeModelID)")

        while true {
            guard !Task.isCancelled else { throw CancellationError() }
            if workingSeconds() >= maximumDurationInSeconds {
                return earlyStopOutcome(toolCallCount: executedToolCallCount, reason: "timed out")
            }
            guard executedToolCallCount < maximumToolCallCount else {
                return earlyStopOutcome(toolCallCount: executedToolCallCount, reason: "hit the step limit")
            }

            let responseJSON: [String: Any]
            do {
                responseJSON = try await postMessagesWithRetry(
                    requestMessages: requestMessages,
                    modelID: activeModelID,
                    apiKey: apiKey,
                    systemPrompt: systemPrompt
                )
            } catch let error as ToolLoopError {
                if case .rateLimited = error, !didDemoteModel, activeModelID != fastModelID {
                    activeModelID = fastModelID
                    didDemoteModel = true
                    print("🧠 Claude agent direct: 429 → demoting to \(fastModelID) once")
                    BrainLog.line("claude loop: 429 → demoting to \(fastModelID) once")
                    continue
                }
                if !didCommitToDirectPath {
                    print("🧠 Claude agent direct: failed before any tool ran (\(error.localizedDescription)) — falling through to serve")
                    BrainLog.line("claude loop: failed before any tool ran (\(error.localizedDescription)) — falling through to serve")
                    return nil
                }
                BrainLog.line("claude loop: failed after \(executedToolCallCount) tool call(s) — \(error.localizedDescription)")
                return failureOutcome(toolCallCount: executedToolCallCount, description: error.localizedDescription)
            } catch {
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                if !didCommitToDirectPath {
                    print("🧠 Claude agent direct: failed before any tool ran (\(error.localizedDescription)) — falling through to serve")
                    BrainLog.line("claude loop: failed before any tool ran (\(error.localizedDescription)) — falling through to serve")
                    return nil
                }
                BrainLog.line("claude loop: failed after \(executedToolCallCount) tool call(s) — \(error.localizedDescription)")
                return failureOutcome(toolCallCount: executedToolCallCount, description: error.localizedDescription)
            }

            guard let assistantContentBlocks = responseJSON["content"] as? [[String: Any]] else {
                if didCommitToDirectPath {
                    return failureOutcome(toolCallCount: executedToolCallCount, description: ToolLoopError.noMessage.localizedDescription)
                }
                print("🧠 Claude agent direct: no assistant content — falling through to serve")
                BrainLog.line("claude loop: no assistant content — falling through to serve")
                return nil
            }
            didCommitToDirectPath = true

            let toolUseBlocks = assistantContentBlocks.filter { ($0["type"] as? String) == "tool_use" }

            if toolUseBlocks.isEmpty {
                // No tool_use blocks = the run is done; the text blocks are
                // the summary (Claude may split prose across several).
                let summary = assistantContentBlocks
                    .filter { ($0["type"] as? String) == "text" }
                    .compactMap { $0["text"] as? String }
                    .joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                print("🧠 Claude agent direct: run finished with summary (\(executedToolCallCount) tool call(s))")
                return AgentRunOutcome(
                    finalSummaryText: summary,
                    toolCallCount: executedToolCallCount,
                    didStopEarly: false,
                    earlyStopReason: nil,
                    failureDescription: nil
                )
            }

            // Echo the assistant turn back (content blocks intact — the
            // tool_use ids MUST round-trip for the results to pair).
            requestMessages.append(["role": "assistant", "content": assistantContentBlocks])

            // Every result of this round rides in ONE user message; a
            // screenshot's JPEG attaches INSIDE its own tool_result.
            var toolResultBlocks: [[String: Any]] = []

            for toolUseBlock in toolUseBlocks {
                guard !Task.isCancelled else { throw CancellationError() }
                if workingSeconds() >= maximumDurationInSeconds {
                    return earlyStopOutcome(toolCallCount: executedToolCallCount, reason: "timed out")
                }

                let callIdentifier = (toolUseBlock["id"] as? String) ?? "call_\(executedToolCallCount + 1)"
                let toolName = (toolUseBlock["name"] as? String) ?? ""
                // Claude sends `input` as a parsed object; the executors
                // take a JSON string — round-trip it (key order is
                // irrelevant, the executors read by key).
                let toolArgumentsJSON: String
                if let inputObject = toolUseBlock["input"] as? [String: Any],
                   let inputData = try? JSONSerialization.data(withJSONObject: inputObject) {
                    toolArgumentsJSON = String(data: inputData, encoding: .utf8) ?? "{}"
                } else {
                    toolArgumentsJSON = "{}"
                }

                let progressDetail = toolProgressDetail(toolName: toolName, argumentsJSON: toolArgumentsJSON)
                let progressLine = progressDetail.isEmpty ? "→ \(toolName)" : "→ \(toolName): \(progressDetail)"
                print("🧠 Claude agent direct: agent step \(executedToolCallCount + 1)/\(maximumToolCallCount) \(progressLine)")
                onToolProgress(progressLine)

                let handlerResult: UIHandlerResult
                if uiHandlerToolNames.contains(toolName), let uiToolHandler {
                    let handlerStartedAt = Date()
                    handlerResult = await uiToolHandler(toolName, toolArgumentsJSON)
                    if toolName == "ask_user" {
                        secondsWaitingOnUser += Date().timeIntervalSince(handlerStartedAt)
                    }
                } else {
                    let syncResultText = await Task.detached {
                        executeToolSynchronously(name: toolName, argumentsJSON: toolArgumentsJSON)
                    }.value
                    handlerResult = (text: syncResultText, imageData: nil)
                }
                guard !Task.isCancelled else { throw CancellationError() }

                executedToolCallCount += 1
                let resultText = String(handlerResult.text.prefix(8000))
                if let screenshotImageData = handlerResult.imageData {
                    toolResultBlocks.append([
                        "type": "tool_result",
                        "tool_use_id": callIdentifier,
                        "content": [
                            [
                                "type": "text",
                                "text": resultText + "\n\nThe attached image is the current screen for this screenshot call — the pixel dimensions and badge legend are above."
                            ],
                            [
                                "type": "image",
                                "source": [
                                    "type": "base64",
                                    "media_type": "image/jpeg",
                                    "data": screenshotImageData.base64EncodedString()
                                ]
                            ]
                        ]
                    ])
                } else {
                    toolResultBlocks.append([
                        "type": "tool_result",
                        "tool_use_id": callIdentifier,
                        "content": resultText
                    ])
                }
            }

            requestMessages.append(["role": "user", "content": toolResultBlocks])
        }
    }

    private static func earlyStopOutcome(toolCallCount: Int, reason: String) -> AgentRunOutcome {
        print("🧠 Claude agent direct: stopped early — \(reason) after \(toolCallCount) tool call(s)")
        return AgentRunOutcome(
            finalSummaryText: "",
            toolCallCount: toolCallCount,
            didStopEarly: true,
            earlyStopReason: reason,
            failureDescription: nil
        )
    }

    private static func failureOutcome(toolCallCount: Int, description: String) -> AgentRunOutcome {
        print("🧠 Claude agent direct: run failed — \(description)")
        return AgentRunOutcome(
            finalSummaryText: "",
            toolCallCount: toolCallCount,
            didStopEarly: false,
            earlyStopReason: nil,
            failureDescription: description
        )
    }

    /// One non-streaming Messages round, with ONE retry on a transient
    /// status (the chat transport's M7/M4.5d retry set). Safe by
    /// construction: a failed request produced no tool_use blocks, so the
    /// retry re-sends the SAME messages and can never double-execute a side
    /// effect; a second failure propagates to the caller's error handling.
    private static func postMessagesWithRetry(
        requestMessages: [[String: Any]],
        modelID: String,
        apiKey: String,
        systemPrompt: String
    ) async throws -> [String: Any] {
        do {
            return try await postMessages(
                requestMessages: requestMessages,
                modelID: modelID,
                apiKey: apiKey,
                systemPrompt: systemPrompt
            )
        } catch let error as ToolLoopError {
            guard case .httpFailure(let statusCode, _) = error,
                  isTransientStatusCode(statusCode),
                  !Task.isCancelled else { throw error }
            print("🧠 Claude agent direct: HTTP \(statusCode) — one retry after 1.5s")
            BrainLog.line("claude loop: transient HTTP \(statusCode) — one retry after 1.5s")
            try await Task.sleep(nanoseconds: 1_500_000_000)
            return try await postMessages(
                requestMessages: requestMessages,
                modelID: modelID,
                apiKey: apiKey,
                systemPrompt: systemPrompt
            )
        }
    }

    private static func isTransientStatusCode(_ statusCode: Int) -> Bool {
        [500, 502, 503, 504, 529].contains(statusCode)
    }

    /// One non-streaming Messages round: native headers, the cacheable
    /// system block (mirrors `ClaudeBrainTransport.streamCompletionOnce`),
    /// `tool_choice` omitted = the API default (auto). Agent runs are
    /// text-only — screenshots arrive back through tool results.
    private static func postMessages(
        requestMessages: [[String: Any]],
        modelID: String,
        apiKey: String,
        systemPrompt: String
    ) async throws -> [String: Any] {
        guard let endpointURL = URL(string: ClaudeBrainTransport.messagesEndpoint) else {
            throw ToolLoopError.invalidResponse
        }
        let requestBody: [String: Any] = [
            "model": modelID,
            "max_tokens": maximumResponseTokens,
            "system": [
                [
                    "type": "text",
                    "text": systemPrompt,
                    "cache_control": ["type": "ephemeral"]
                ]
            ],
            "tools": toolDefinitions,
            "messages": requestMessages,
            // Top-level automatic caching moves a second breakpoint to the
            // END of the conversation every round. Without it each round
            // re-processed every earlier tool result and screenshot uncached
            // — a 15-round GUI run re-read a dozen screenshots per round,
            // which is why those runs crawled. The history is append-only
            // (assistant blocks echoed intact), so each round reads the
            // previous round's prefix from cache.
            "cache_control": ["type": "ephemeral"],
            // Multistep tool use: `medium` on both tiers (Haiku 5.5's
            // default; Sonnet 5.5 defaults to `high`, slower per round).
            "output_config": ["effort": "medium"]
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: requestBody) else {
            throw ToolLoopError.invalidResponse
        }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeoutInSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(ClaudeBrainTransport.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        request.httpBody = bodyData

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ToolLoopError.invalidResponse
        }
        if httpResponse.statusCode == 429 { throw ToolLoopError.rateLimited }
        guard (200..<300).contains(httpResponse.statusCode) else {
            let bodySnippet = String(data: data.prefix(300), encoding: .utf8) ?? ""
            throw ToolLoopError.httpFailure(statusCode: httpResponse.statusCode, bodySnippet: bodySnippet)
        }
        guard let responseJSON = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ToolLoopError.invalidResponse
        }
        return responseJSON
    }

    /// Console detail for one pending tool call (mirrors the serve path's
    /// "→ bash: <command>" / "→ read: <path>" shape, extended for the M5
    /// unified tools) — verbatim port of the Gemini loop's helper.
    private static func toolProgressDetail(toolName: String, argumentsJSON: String) -> String {
        guard let arguments = try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any] else {
            return ""
        }
        if let command = arguments["command"] as? String {
            return String(command.prefix(80))
        }
        if let script = arguments["script"] as? String {
            return String(script.prefix(80))
        }
        if let path = arguments["path"] as? String {
            return path
        }
        if let seconds = arguments["seconds"] {
            return "\(seconds)s"
        }
        if let question = arguments["question"] as? String {
            return String(question.prefix(80))
        }
        if let action = arguments["action"] as? String {
            switch action {
            case "click":
                return "click (\(arguments["x"] ?? "?"), \(arguments["y"] ?? "?"))"
            case "click_element":
                return "element \(arguments["element"] ?? "?")"
            case "type":
                if let typedText = arguments["text"] as? String {
                    return "type \"\(typedText.prefix(40))\""
                }
                return "type"
            case "key":
                return "key \(arguments["key"] ?? "?")"
            case "hotkey":
                if let keyNames = arguments["keys"] as? [String] {
                    return keyNames.joined(separator: "+")
                }
                return "hotkey"
            case "scroll":
                return "scroll (\(arguments["dx"] ?? "?"), \(arguments["dy"] ?? "?"))"
            default:
                return action
            }
        }
        return ""
    }

    // MARK: - Local tool executors

    // Verbatim copies of `GeminiAgentToolLoop`'s executors (nonisolated,
    // off-main on purpose): C4 deleted that file, so the Claude loop owns
    // its own copy — no dependency on code scheduled for removal.

    /// Runs one tool call to completion. Off-main on purpose (blocking
    /// file/process IO) — spawned via `Task.detached` from the runner.
    nonisolated private static func executeToolSynchronously(name: String, argumentsJSON: String) -> String {
        guard let arguments = try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any] else {
            return "error: arguments were not valid JSON"
        }
        switch name {
        case "bash":
            guard let command = arguments["command"] as? String, !command.isEmpty else {
                return "error: missing command"
            }
            return runBashCommand(command)
        case "read":
            guard let path = arguments["path"] as? String, !path.isEmpty else {
                return "error: missing path"
            }
            return readTextFile(atPath: path)
        case "write":
            guard let path = arguments["path"] as? String, !path.isEmpty else {
                return "error: missing path"
            }
            guard let content = arguments["content"] as? String else {
                return "error: missing content"
            }
            return writeTextFile(content, atPath: path)
        case "edit":
            guard let path = arguments["path"] as? String, !path.isEmpty else {
                return "error: missing path"
            }
            guard let oldString = arguments["old_string"] as? String, !oldString.isEmpty else {
                return "error: missing old_string"
            }
            let newString = (arguments["new_string"] as? String) ?? ""
            return editTextFile(path: path, oldString: oldString, newString: newString)
        default:
            return "error: unknown tool '\(name)'"
        }
    }

    /// Bash with no executor-level blocks (M5 full unblock — a locked user
    /// decision): sudo just fails because nothing can prompt for a password.
    /// 30 s wall clock, combined stdout+stderr, home as cwd.
    nonisolated private static func runBashCommand(_ command: String) -> String {
        let workDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let temporaryDirectoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lazy-agent-tools", isDirectory: true)
        try? FileManager.default.createDirectory(at: temporaryDirectoryURL, withIntermediateDirectories: true)
        let runIdentifier = UUID().uuidString
        let standardOutputURL = temporaryDirectoryURL.appendingPathComponent("\(runIdentifier).out")
        let standardErrorURL = temporaryDirectoryURL.appendingPathComponent("\(runIdentifier).err")
        FileManager.default.createFile(atPath: standardOutputURL.path, contents: nil)
        FileManager.default.createFile(atPath: standardErrorURL.path, contents: nil)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-lc", command]
        process.currentDirectoryURL = workDirectoryURL
        guard let standardOutputHandle = try? FileHandle(forWritingTo: standardOutputURL),
              let standardErrorHandle = try? FileHandle(forWritingTo: standardErrorURL) else {
            return "error: could not open output files"
        }
        process.standardOutput = standardOutputHandle
        process.standardError = standardErrorHandle

        do {
            try process.run()
        } catch {
            return "error: could not launch command — \(error.localizedDescription)"
        }

        let timeoutItem = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: timeoutItem)
        process.waitUntilExit()
        timeoutItem.cancel()

        try? standardOutputHandle.close()
        try? standardErrorHandle.close()

        let standardOutputText = (try? String(contentsOf: standardOutputURL, encoding: .utf8)) ?? ""
        let standardErrorText = (try? String(contentsOf: standardErrorURL, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(at: standardOutputURL)
        try? FileManager.default.removeItem(at: standardErrorURL)

        var combinedOutput = standardOutputText
        if !standardErrorText.isEmpty {
            combinedOutput += (combinedOutput.isEmpty ? "" : "\n") + standardErrorText
        }
        let didTimeOut = timeoutItem.isCancelled == false && process.terminationReason == .uncaughtSignal
        let trimmedOutput = String(combinedOutput.prefix(6000))
        if didTimeOut {
            return "timed out after 30s (killed)\n" + trimmedOutput
        }
        if process.terminationStatus != 0 {
            return "exit code \(process.terminationStatus)\n" + trimmedOutput
        }
        return trimmedOutput.isEmpty ? "(no output)" : trimmedOutput
    }

    nonisolated private static func readTextFile(atPath path: String) -> String {
        let expandedPath = (path as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expandedPath, isDirectory: &isDirectory) else {
            return "error: no such file — \(expandedPath)"
        }
        if isDirectory.boolValue {
            return "error: path is a directory — \(expandedPath)"
        }
        guard let fileContents = try? String(contentsOf: URL(fileURLWithPath: expandedPath), encoding: .utf8) else {
            return "error: could not read \(expandedPath) as UTF-8 text"
        }
        if fileContents.utf8.count > 100_000 {
            let prefixBytes = Data(fileContents.utf8.prefix(100_000))
            let truncatedText = String(decoding: prefixBytes, as: UTF8.self)
            return truncatedText + "\n…(truncated at 100KB — file is \(fileContents.utf8.count) bytes)"
        }
        return fileContents
    }

    nonisolated private static func writeTextFile(_ content: String, atPath path: String) -> String {
        guard content.utf8.count <= 1_000_000 else {
            return "error: content over the 1MB write cap"
        }
        let expandedPath = (path as NSString).expandingTildeInPath
        let fileURL = URL(fileURLWithPath: expandedPath)
        let parentDirectoryURL = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDirectoryURL, withIntermediateDirectories: true)
            try content.write(to: fileURL, atomically: true, encoding: .utf8)
        } catch {
            return "error: could not write \(expandedPath) — \(error.localizedDescription)"
        }
        return "wrote \(content.utf8.count) bytes to \(expandedPath)"
    }

    nonisolated private static func editTextFile(path: String, oldString: String, newString: String) -> String {
        let expandedPath = (path as NSString).expandingTildeInPath
        guard let fileContents = try? String(contentsOf: URL(fileURLWithPath: expandedPath), encoding: .utf8) else {
            return "error: could not read \(expandedPath) as UTF-8 text"
        }
        let occurrenceCount = fileContents.components(separatedBy: oldString).count - 1
        if occurrenceCount == 0 {
            return "error: old_string not found in \(expandedPath)"
        }
        if occurrenceCount > 1 {
            return "error: old_string occurs \(occurrenceCount) times in \(expandedPath) — provide more surrounding context"
        }
        let editedContents = fileContents.replacingOccurrences(of: oldString, with: newString)
        do {
            try editedContents.write(to: URL(fileURLWithPath: expandedPath), atomically: true, encoding: .utf8)
        } catch {
            return "error: could not write \(expandedPath) — \(error.localizedDescription)"
        }
        return "edited \(expandedPath)"
    }
}
