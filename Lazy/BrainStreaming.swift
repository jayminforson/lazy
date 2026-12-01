//
//  BrainStreaming.swift
//  Clicky
//
//  The reply shapes every brain link shares: the streamed reply, the
//  sentence-by-sentence streamer that feeds early speech and the live chat
//  bubble, and an agent run's outcome. They lived inside the opencode serve
//  client until that link was removed; the Claude, Ollama and agent-loop
//  code still use them unchanged.
//

import Foundation

/// The model's reply, plus the prefix already queued for speech via
/// `onSentenceReady` (so the caller speaks only the remainder).
struct StreamedReply {
    /// Full reply text including any [POINT:...] tag — authoritative.
    let fullReplyText: String
    /// Exact prefix of `fullReplyText` already delivered sentence-by-
    /// sentence through `onSentenceReady`. Empty when no early speech
    /// happened.
    let alreadySpokenReplyPrefix: String
}

/// Result of a multi-step agent run (the direct Claude tool loop).
struct AgentRunOutcome {
    /// The model's final one-line summary after tools finished (may be
    /// empty when the run was stopped before the model could summarize).
    let finalSummaryText: String
    /// Number of distinct tool calls observed during the run.
    let toolCallCount: Int
    /// True when the run was stopped early (timeout, tool cap, or the
    /// user cancelled).
    let didStopEarly: Bool
    /// Short reason for an early stop: "timed out", "hit the step
    /// limit", "cancelled".
    let earlyStopReason: String?
    /// Non-nil when the run failed outright (server/bridge error).
    let failureDescription: String?
}

/// Accumulates streamed deltas and emits complete sentences as they
/// appear. Sentence emission stops entirely once "[" is seen — that's
/// the [POINT:...] tag, which must never be spoken and is handled by
/// the caller after the full reply arrives.
///
/// Also reports the accumulated reply text (cut at any trailing POINT
/// tag) via `onDelta` so a text UI can render the reply live while the
/// model is still generating.
/// Shared by `ClaudeBrainTransport` and `OllamaBrainTransport` so every
/// link speaks and displays with the same contract.
@MainActor
final class SentenceStreamer {
    private var unemittedText = ""
    private var emittedSentenceText = ""
    private var accumulatedReplyText = ""
    private let onSentenceReady: ((String) -> Void)?
    private let onDelta: ((String) -> Void)?

    init(onSentenceReady: ((String) -> Void)?, onDelta: ((String) -> Void)?) {
        self.onSentenceReady = onSentenceReady
        self.onDelta = onDelta
    }

    /// Exact prefix of the reply already delivered for speech.
    var alreadySpokenReplyPrefix: String { emittedSentenceText }

    /// Accumulated reply text with any trailing [POINT:...] tag cut off —
    /// safe to display verbatim.
    var displayText: String {
        if let pointTagStartIndex = accumulatedReplyText.firstIndex(of: "[") {
            return String(accumulatedReplyText[..<pointTagStartIndex])
        }
        return accumulatedReplyText
    }

    func appendDelta(_ deltaText: String) {
        accumulatedReplyText += deltaText
        if accumulatedReplyText.contains("[") {
            // POINT tag begun — the display text is now frozen at the
            // pre-tag content. Report that final text once, then stop.
            if !hasReportedFrozenDisplayText {
                hasReportedFrozenDisplayText = true
                onDelta?(displayText)
            }
        } else {
            onDelta?(displayText)
        }

        unemittedText += deltaText
        guard !unemittedText.contains("[") else { return }
        while let (sentence, remainder) = Self.extractFirstSentence(from: unemittedText) {
            unemittedText = remainder
            emittedSentenceText += sentence
            onSentenceReady?(sentence)
        }
    }

    private var hasReportedFrozenDisplayText = false

    /// Splits off the first whitespace-terminated sentence in `text`.
    /// Returns nil when no complete sentence is present yet (or the
    /// terminator looks like an ellipsis, e.g. "..." or "wait...").
    private static func extractFirstSentence(from text: String) -> (sentence: String, remainder: String)? {
        let characters = Array(text)
        var scanIndex = 0

        while scanIndex < characters.count {
            let character = characters[scanIndex]
            guard character == "." || character == "!" || character == "?" else {
                scanIndex += 1
                continue
            }

            // Consume repeated terminators ("?!", "...").
            var terminatorEnd = scanIndex + 1
            while terminatorEnd < characters.count,
                  characters[terminatorEnd] == "." || characters[terminatorEnd] == "!" || characters[terminatorEnd] == "?" {
                terminatorEnd += 1
            }
            // Consume closing quotes/brackets after the terminator.
            while terminatorEnd < characters.count,
                  characters[terminatorEnd] == "\"" || characters[terminatorEnd] == "'"
                    || characters[terminatorEnd] == ")" || characters[terminatorEnd] == "]"
                    || characters[terminatorEnd] == "\u{201D}" || characters[terminatorEnd] == "\u{2019}" {
                terminatorEnd += 1
            }

            // An ellipsis ("...") is a pause, not a sentence end.
            if character == "." && terminatorEnd - scanIndex >= 3 {
                scanIndex = terminatorEnd
                continue
            }

            // Terminator at the very end of the buffer: wait for more deltas.
            guard terminatorEnd < characters.count else { return nil }

            if characters[terminatorEnd].isWhitespace {
                let sentence = String(characters[0..<terminatorEnd])
                let remainder = String(characters[terminatorEnd...])
                guard !sentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                return (sentence, remainder)
            }

            scanIndex = terminatorEnd + 1
        }

        return nil
    }
}
