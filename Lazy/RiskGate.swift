//
//  RiskGate.swift
//  Clicky
//
//  M5.3 — risky-action gate (locked user decision: "confirm risky only").
//  Sending messages, deleting beyond the Trash, and purchases pause for a
//  spoken/typed yes-or-no before anything executes; every other action
//  still runs instantly (M5's "say it, done instantly" stays intact for
//  non-risky work). Pure classification — parking/delivery live in
//  CompanionManager.
//

import Foundation

/// The user's answer to a confirmation question.
enum RiskConfirmationAnswer {
    case yes
    case no
}

enum RiskGate {

    // Word-boundary cues over run goals. Kept deliberately broad: a false
    // positive costs one spoken "yes", a miss costs real data. (Moving TO
    // the Trash is reversible and not gated; emptying it is, and lives in
    // isRiskyActionTask instead.)
    private static let sendCuePattern = #"\b(send|sending|email|e-mail|mail|message|dm|tweet|post|publish|submit|upload|forward|reply|share|airdrop|dispatch|deliver)\b"#
    private static let deleteCuePattern = #"\b(delete|deleting|remove|removing|erase|erasing|purge|shred|wipe|format|uninstall|empty|forever|permanently)\b|\brm\s"#
    private static let purchaseCuePattern = #"\b(buy|buying|purchase|purchasing|order|ordering|checkout|subscribe|subscription|payment|pay|rent|donate|bid)\b"#

    /// Risky instant tasks — the parsed ActionTask itself is the ground
    /// truth (no keyword guessing on this path).
    static func isRiskyActionTask(_ actionTask: CompanionManager.ActionTask) -> Bool {
        switch actionTask {
        case .emptyTrash:
            // Emptying the Trash is permanent — beyond-trash deletion.
            return true
        case .sendMessage, .sendWhatsApp:
            // S2/S3 — a sent message can't be unsent: always ask.
            return true
        default:
            return false
        }
    }

    /// Risky [AGENT:] / [GUI:] run goals, classified on the goal text.
    static func isRiskyRunGoal(_ runGoal: String) -> Bool {
        let lowercasedGoal = runGoal.lowercased()
        for cuePattern in [sendCuePattern, deleteCuePattern, purchaseCuePattern] {
            if lowercasedGoal.range(of: cuePattern, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    static func confirmationQuestion(forActionTask actionTask: CompanionManager.ActionTask) -> String {
        switch actionTask {
        case .emptyTrash:
            return "That empties the Trash for good. Should I go ahead?"
        case .sendMessage(let recipient, let text):
            return "I'll text \(recipient): \u{201C}\(text)\u{201D}. Should I send it?"
        case .sendWhatsApp(let recipient, let text):
            return "I'll WhatsApp \(recipient): \u{201C}\(text)\u{201D}. Should I send it?"
        default:
            return "That's a permanent change. Should I go ahead?"
        }
    }

    static func confirmationQuestion(forRunGoal runGoal: String) -> String {
        "That means: \(runGoal). Should I go ahead?"
    }

    // Strict whole-string answers, mirroring the guide-intent matcher's
    // plain-phrase style. Anything else is NOT an answer (a pending ask is
    // superseded by whatever the user actually said).
    private static let yesAnswerPhrases: Set<String> = [
        "yes", "yeah", "yep", "yup", "yah", "sure", "yes please", "yeah please",
        "do it", "go ahead", "go for it", "proceed", "confirm", "confirmed",
        "ok", "okay", "sounds good", "please do", "affirmative", "that's right",
        "correct", "definitely", "of course", "y"
    ]
    private static let noAnswerPhrases: Set<String> = [
        "no", "nope", "nah", "no thanks", "no thank you", "don't", "do not",
        "cancel", "stop", "abort", "never mind", "nevermind", "skip",
        "don't do it", "dont do it", "leave it", "negative", "not now", "n"
    ]

    static func answer(matching messageText: String) -> RiskConfirmationAnswer? {
        // S6 — spoken answers arrive punctuated and padded ("Yes, send it.",
        // "No, don't send it"), which the old whole-string match missed, so
        // the yes fell through to the brain. Punctuation is stripped and a
        // SHORT answer that opens with a yes/no word counts; anything with a
        // negation or a change request is never a yes.
        let words = messageText
            .lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }
        let normalizedText = words.joined(separator: " ")
        if yesAnswerPhrases.contains(normalizedText) { return .yes }
        if noAnswerPhrases.contains(normalizedText) { return .no }
        guard !words.isEmpty, words.count <= 7 else { return nil }

        let negations: Set<String> = ["no", "not", "don't", "dont", "never", "cancel", "stop", "wait", "hold", "nope", "nah"]
        let changeWords: Set<String> = ["change", "edit", "instead", "but", "rewrite", "make", "add", "remove", "shorter", "longer"]
        let first = words[0]
        if ["no", "nope", "nah", "don't", "dont", "cancel", "stop", "never"].contains(first) {
            return .no
        }
        let yesOpeners: Set<String> = ["yes", "yeah", "yep", "yup", "sure", "ok", "okay", "alright", "send", "go", "do", "please", "absolutely", "definitely"]
        // Every word must belong to a yes-shaped answer — "okay, what's the
        // weather?" opens with "okay" but must never confirm a pending send.
        let yesVocabulary: Set<String> = yesOpeners.union([
            "it", "ahead", "that", "that's", "thats", "right", "correct", "fine", "now", "the", "message",
            "text", "whatsapp", "email", "reply", "sounds", "good", "great", "perfect", "thanks", "thank",
            "you", "and", "just", "is", "looks", "proceed", "for", "me", "on", "send", "sent"
        ])
        guard yesOpeners.contains(first),
              words.allSatisfy({ yesVocabulary.contains($0) }),
              !words.contains(where: { negations.contains($0) || changeWords.contains($0) }) else { return nil }
        // "please" / "go" / "do" alone must still be about doing it.
        if ["please", "go", "do"].contains(first) {
            let joined = normalizedText
            guard joined.contains("send") || joined.contains("go ahead") || joined.contains("do it") || joined.contains("proceed") else { return nil }
        }
        return .yes
    }
}
