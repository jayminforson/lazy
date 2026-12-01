//
//  EmailDraftService.swift
//  Clicky
//
//  M6.4 — reply drafting + approval binding, ported from Lazy's
//  app/services/drafts.py: the exact DRAFT_SYSTEM_PROMPT, the Claude fast
//  model (strict $0 — same free key as the brain, C3), a
//  simple fallback reply when the model fails, and the SHA-256-prefix
//  content hash that binds an approval to the exact body (PRD F-13 — an
//  edit after approval invalidates it). The lifecycle (create → approve →
//  send → audit) lives in MailManager; this file is the pure piece.
//

import CryptoKit
import Foundation

enum EmailDraftService {

    /// Lazy's DRAFT_SYSTEM_PROMPT, verbatim.
    static let draftSystemPrompt = """
    You are an email drafting assistant. Given an original email, draft a \
    short, professional reply. Return ONLY the reply body — no greeting \
    like 'Hi', no signature, no subject line, no preamble. Keep it under \
    150 words. Be direct and helpful.
    """

    static let draftTokens = 200

    /// Lazy's `_hash_draft`: exact-content hash bound to the approval.
    static func hashDraft(_ body: String) -> String {
        let digest = SHA256.hash(data: Data(body.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(16))
    }

    /// Lazy's `extract_reply_address`: "Name <addr@x.com>" → addr; falls
    /// back to the first bare address. (Sync already stores the parsed
    /// address separately — this is the header-shaped fallback.)
    static func extractReplyAddress(from header: String) -> String? {
        if let match = header.range(of: #"<([^>]+)>"#, options: .regularExpression) {
            let inner = header[match]
            let address = String(inner.dropFirst().dropLast())
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if address.contains("@") { return address }
        }
        return header.range(of: #"[\w.+-]+@[\w.-]+"#, options: .regularExpression)
            .map { String(header[$0]) }
    }

    /// Lazy's `make_draft_prompt`, same shape.
    static func makeDraftPrompt(originalSubject: String, originalBody: String, userInstruction: String) -> String {
        var parts = ["Original subject: \(originalSubject)", "Original email:\n\(String(originalBody.prefix(4000)))"]
        if !userInstruction.isEmpty {
            parts.append("User instruction for the reply: \(userInstruction)")
        }
        parts.append("Draft the reply body:")
        return parts.joined(separator: "\n\n")
    }

    /// Generate the reply body. Claude fast model; on any failure Lazy's
    /// fallback: the user's instruction verbatim, else a simple ack.
    static func generateReplyBody(originalSubject: String, originalBody: String, userInstruction: String) async -> String {
        if let body = await claudeDraft(subject: originalSubject, body: originalBody, instruction: userInstruction) {
            return body
        }
        if !userInstruction.isEmpty {
            return userInstruction
        }
        return "Thanks for your email. I'll get back to you soon."
    }

    // MARK: - Claude fast model (fast tier, key already on disk)

    private static func claudeDraft(subject: String, body: String, instruction: String) async -> String? {
        let apiKey = ClaudeBrainTransport.loadAPIKey()
        guard !apiKey.isEmpty, let url = URL(string: ClaudeBrainTransport.messagesEndpoint) else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(ClaudeBrainTransport.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // C3: no temperature — the draft runs at the API default (the
        // Gemini-era temp 0.3 was dropped when this moved to Claude).
        let payload: [String: Any] = [
            "model": ClaudeBrainTransport.modelID(for: "fast"),
            "max_tokens": draftTokens,
            "system": draftSystemPrompt,
            "messages": [
                ["role": "user", "content": makeDraftPrompt(originalSubject: subject, originalBody: body, userInstruction: instruction)]
            ]
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let blocks = json["content"] as? [[String: Any]]
            else { return nil }
            // Claude's Messages API returns content blocks, not a bare string.
            let content = blocks
                .filter { ($0["type"] as? String) == "text" }
                .compactMap { $0["text"] as? String }
                .joined(separator: "\n")

            var text = content.trimmingCharacters(in: .whitespacesAndNewlines)
            // Free models drift: strip wrapping quotes and a stray label
            // line the prompt forbade.
            if text.hasPrefix("\""), text.hasSuffix("\""), text.count > 2 {
                text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            text = text.replacingOccurrences(of: #"(?i)^reply body:\s*"#, with: "", options: .regularExpression)
            guard !text.isEmpty else { return nil }
            if text.count > 1200 {
                text = String(text.prefix(1197)) + "…"
            }
            return text
        } catch {
            return nil
        }
    }
}
