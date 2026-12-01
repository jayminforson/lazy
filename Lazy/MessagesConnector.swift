//
//  MessagesConnector.swift
//  Clicky
//
//  S2 — iMessage / SMS: read the Messages history and send messages.
//
//  READ: straight from `~/Library/Messages/chat.db` (SQLite, opened
//  read-only). macOS guards that file with Full Disk Access, which an app
//  cannot request — the user adds Clicky in System Settings → Privacy &
//  Security → Full Disk Access (Settings → Connectors → Messages opens the
//  pane and reveals the app). Since macOS 13 most message text lives only in
//  `attributedBody` (an archived NSAttributedString), so `decodeBody` pulls
//  the string out of that blob. Phone numbers / emails are turned into names
//  with Contacts when that connector is on.
//
//  SEND: `[TASK:imessage <who> | <text>]` → the M5.3 yes/no gate ALWAYS asks
//  first (RiskGate: sending is risky by definition), then Messages sends via
//  AppleScript (iMessage, falling back to SMS). Recipient text never enters
//  the script source — it travels in argv.
//
//  Never on the main actor: the database and Contacts reads run detached.
//

import Contacts
import Foundation
import SQLite3

enum MessagesConnector {
    nonisolated static var databasePath: String {
        NSHomeDirectory() + "/Library/Messages/chat.db"
    }

    /// One open(2) — TCC refuses it with EPERM until Full Disk Access is
    /// granted, so this is the honest permission check (cheap enough for
    /// the Settings card).
    nonisolated static func hasAccess() -> Bool {
        let descriptor = open(databasePath, O_RDONLY)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }

    nonisolated static let fullDiskAccessHint =
        "Messages needs Full Disk Access: System Settings → Privacy & Security → Full Disk Access → add Clicky (Lazy), then ask again."

    // MARK: - attributedBody decoding

    /// Pulls the plain string out of an archived NSAttributedString
    /// (typedstream). Layout after the class name "NSString": five header
    /// bytes, then a length (one byte; 0x81 = two-byte little-endian length
    /// follows; 0x82 = three-byte), then the UTF-8 text.
    nonisolated static func decodeAttributedBody(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        let marker = Array("NSString".utf8)
        guard bytes.count > marker.count + 6,
              let start = (0...(bytes.count - marker.count)).first(where: { index in
                  bytes[index..<(index + marker.count)].elementsEqual(marker)
              }) else { return nil }
        var cursor = start + marker.count + 5
        guard cursor < bytes.count else { return nil }
        var length = Int(bytes[cursor])
        cursor += 1
        if length == 0x81 {
            guard cursor + 2 <= bytes.count else { return nil }
            length = Int(bytes[cursor]) | (Int(bytes[cursor + 1]) << 8)
            cursor += 2
        } else if length == 0x82 {
            guard cursor + 3 <= bytes.count else { return nil }
            length = Int(bytes[cursor]) | (Int(bytes[cursor + 1]) << 8) | (Int(bytes[cursor + 2]) << 16)
            cursor += 3
        }
        guard length > 0, cursor + length <= bytes.count else { return nil }
        let text = String(decoding: bytes[cursor..<(cursor + length)], as: UTF8.self)
        return text.isEmpty ? nil : text
    }

    // MARK: - Database plumbing

    private struct Row {
        let chatID: Int64
        let chatIdentifier: String
        let chatName: String?
        let isGroup: Bool
        let handle: String?
        let isFromMe: Bool
        let date: Date
        let text: String
    }

    /// Messages in date order (newest first), tapbacks and system items
    /// skipped, text decoded. `whereClause` filters on m/c/h aliases.
    nonisolated private static func fetchRows(
        whereClause: String,
        bindings: [String],
        limit: Int
    ) -> [Row]? {
        var database: OpaquePointer?
        guard sqlite3_open_v2(databasePath, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else {
            sqlite3_close(database)
            return nil
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 1500)
        let sql = """
        SELECT c.ROWID, c.chat_identifier, c.display_name, c.style, h.id, m.is_from_me, m.date, m.text, m.attributedBody
        FROM message m
        JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
        JOIN chat c ON c.ROWID = cmj.chat_id
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        WHERE m.associated_message_type = 0 AND m.item_type = 0 \(whereClause.isEmpty ? "" : "AND (\(whereClause))")
        ORDER BY m.date DESC
        LIMIT \(limit);
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in bindings.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient)
        }

        func text(_ column: Int32) -> String? {
            guard let pointer = sqlite3_column_text(statement, column) else { return nil }
            return String(cString: pointer)
        }

        var rows: [Row] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            var body = text(7) ?? ""
            if body.isEmpty, let blob = sqlite3_column_blob(statement, 8) {
                let size = Int(sqlite3_column_bytes(statement, 8))
                body = decodeAttributedBody(Data(bytes: blob, count: size)) ?? ""
            }
            // U+FFFC = attachment placeholder.
            body = body.replacingOccurrences(of: "\u{FFFC}", with: "[attachment]")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            let rawDate = sqlite3_column_int64(statement, 6)
            // Nanoseconds since 2001 on modern macOS, seconds on very old DBs.
            let seconds = rawDate > 10_000_000_000 ? Double(rawDate) / 1_000_000_000 : Double(rawDate)
            rows.append(Row(
                chatID: sqlite3_column_int64(statement, 0),
                chatIdentifier: text(1) ?? "",
                chatName: text(2).flatMap { $0.isEmpty ? nil : $0 },
                isGroup: sqlite3_column_int(statement, 3) == 43,
                handle: text(4),
                isFromMe: sqlite3_column_int(statement, 5) == 1,
                date: Date(timeIntervalSinceReferenceDate: seconds),
                text: body
            ))
        }
        return rows
    }

    // MARK: - Names (Contacts)

    /// Last nine digits — matches "+233 24 123 4567" with "0241234567".
    nonisolated static func phoneKey(_ raw: String) -> String? {
        let digits = raw.filter(\.isNumber)
        guard digits.count >= 7 else { return nil }
        return String(digits.suffix(9))
    }

    nonisolated private static func handleKey(_ handle: String) -> String {
        handle.contains("@") ? handle.lowercased() : (phoneKey(handle) ?? handle.lowercased())
    }

    /// handle key → contact name, for every contact with a phone or email.
    nonisolated private static func contactNameMap() -> [String: String] {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { return [:] }
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactOrganizationNameKey,
                    CNContactPhoneNumbersKey, CNContactEmailAddressesKey] as [CNKeyDescriptor]
        var map: [String: String] = [:]
        let request = CNContactFetchRequest(keysToFetch: keys)
        try? CNContactStore().enumerateContacts(with: request) { contact, _ in
            let name = [contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " ")
            let display = name.isEmpty ? contact.organizationName : name
            guard !display.isEmpty else { return }
            for phone in contact.phoneNumbers {
                if let key = phoneKey(phone.value.stringValue) { map[key] = display }
            }
            for email in contact.emailAddresses {
                map[String(email.value).lowercased()] = display
            }
        }
        return map
    }

    /// Phones + emails of the contacts whose name matches.
    nonisolated private static func handles(forContactNamed name: String) -> (keys: Set<String>, names: [String]) {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { return ([], []) }
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactPhoneNumbersKey, CNContactEmailAddressesKey] as [CNKeyDescriptor]
        let contacts = (try? CNContactStore().unifiedContacts(
            matching: CNContact.predicateForContacts(matchingName: name), keysToFetch: keys
        )) ?? []
        var handleKeys: Set<String> = []
        var names: [String] = []
        for contact in contacts.prefix(5) {
            names.append([contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " "))
            for phone in contact.phoneNumbers {
                if let key = phoneKey(phone.value.stringValue) { handleKeys.insert(key) }
            }
            for email in contact.emailAddresses { handleKeys.insert(String(email.value).lowercased()) }
        }
        return (handleKeys, names)
    }

    nonisolated private static func format(_ rows: [Row], names: [String: String], showChat: Bool) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE d MMM h:mm a"
        return rows.map { row in
            let sender = row.isFromMe
                ? "me"
                : (row.handle.map { names[handleKey($0)] ?? $0 } ?? "them")
            var prefix = "\(formatter.string(from: row.date)) · \(sender)"
            if showChat {
                prefix += " · in \(chatTitle(row, names: names))"
            }
            return "- \(prefix): \(row.text.replacingOccurrences(of: "\n", with: " ").prefix(400))"
        }.joined(separator: "\n")
    }

    nonisolated private static func chatTitle(_ row: Row, names: [String: String]) -> String {
        if let chatName = row.chatName { return chatName }
        if row.isGroup { return "a group chat" }
        return names[handleKey(row.chatIdentifier)] ?? row.chatIdentifier
    }

    // MARK: - Read API (the chat brain's `messages` tool)

    /// contact → that person's conversation (newest 25, oldest first);
    /// query → matching messages across all chats; neither → the most
    /// recent conversations with their last message.
    nonisolated static func lookup(contact: String, query: String) async -> (text: String, isError: Bool) {
        guard hasAccess() else { return (fullDiskAccessHint, true) }
        return await Task.detached(priority: .userInitiated) { () -> (String, Bool) in
            let names = contactNameMap()
            if !contact.isEmpty {
                return conversation(with: contact, names: names)
            }
            if !query.isEmpty {
                return search(query, names: names)
            }
            return recentConversations(names: names)
        }.value
    }

    nonisolated private static func conversation(with contact: String, names: [String: String]) -> (String, Bool) {
        let resolved = handles(forContactNamed: contact)
        var handleKeys = resolved.keys
        if let key = phoneKey(contact) { handleKeys.insert(key) }
        if contact.contains("@") { handleKeys.insert(contact.lowercased()) }

        // Candidate chats: 1:1 chats whose identifier matches one of the
        // person's handles, plus chats whose display name contains the text.
        guard let recent = fetchRows(whereClause: "", bindings: [], limit: 4_000) else {
            return ("couldn't open the Messages database.", true)
        }
        let lowered = contact.lowercased()
        let matching = recent.filter { row in
            if !row.isGroup, handleKeys.contains(handleKey(row.chatIdentifier)) { return true }
            if let chatName = row.chatName, chatName.lowercased().contains(lowered) { return true }
            if !row.isGroup, (names[handleKey(row.chatIdentifier)] ?? "").lowercased().contains(lowered) { return true }
            return false
        }
        guard !matching.isEmpty else {
            if handleKeys.isEmpty && CNContactStore.authorizationStatus(for: .contacts) != .authorized {
                return ("no conversation found for \"\(contact)\". Contacts isn't connected, so I can only match phone numbers or group names — connect Contacts in Home → Settings → Connectors.", false)
            }
            return ("no recent conversation with \"\(contact)\".", false)
        }
        let newest = Array(matching.prefix(25)).reversed()
        let title = chatTitle(matching[0], names: names)
        return ("conversation with \(title) (oldest first, newest last):\n" + format(Array(newest), names: names, showChat: false), false)
    }

    nonisolated private static func search(_ query: String, names: [String: String]) -> (String, Bool) {
        guard let recent = fetchRows(whereClause: "", bindings: [], limit: 6_000) else {
            return ("couldn't open the Messages database.", true)
        }
        let lowered = query.lowercased()
        let hits = recent.filter { $0.text.lowercased().contains(lowered) }.prefix(15)
        guard !hits.isEmpty else { return ("no recent messages mention \"\(query)\".", false) }
        return ("messages mentioning \"\(query)\" (newest first):\n" + format(Array(hits), names: names, showChat: true), false)
    }

    nonisolated private static func recentConversations(names: [String: String]) -> (String, Bool) {
        guard let recent = fetchRows(whereClause: "", bindings: [], limit: 800) else {
            return ("couldn't open the Messages database.", true)
        }
        var seen: Set<Int64> = []
        var latest: [Row] = []
        for row in recent where !seen.contains(row.chatID) {
            seen.insert(row.chatID)
            latest.append(row)
            if latest.count == 12 { break }
        }
        guard !latest.isEmpty else { return ("no messages yet.", false) }
        return ("most recent conversations (last message in each):\n" + format(latest, names: names, showChat: true), false)
    }

    // MARK: - Send

    /// Phone/email typed directly, or a Contacts name → the best handle
    /// (mobile/iPhone number first, then any number, then email).
    nonisolated static func resolveRecipient(_ recipient: String) async -> Result<(handle: String, display: String), RecipientError> {
        let trimmed = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("@") || (phoneKey(trimmed) != nil && trimmed.filter(\.isLetter).isEmpty) {
            return .success((trimmed, trimmed))
        }
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else {
            return .failure(.contactsOff)
        }
        return await Task.detached(priority: .userInitiated) { () -> Result<(handle: String, display: String), RecipientError> in
            let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactPhoneNumbersKey, CNContactEmailAddressesKey] as [CNKeyDescriptor]
            let contacts = ((try? CNContactStore().unifiedContacts(
                matching: CNContact.predicateForContacts(matchingName: trimmed), keysToFetch: keys
            )) ?? []).filter { !$0.phoneNumbers.isEmpty || !$0.emailAddresses.isEmpty }
            func fullName(_ contact: CNContact) -> String {
                [contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " ")
            }
            let exact = contacts.filter { fullName($0).lowercased() == trimmed.lowercased() }
            let chosen: CNContact
            if exact.count == 1 {
                chosen = exact[0]
            } else if contacts.count == 1 {
                chosen = contacts[0]
            } else if contacts.isEmpty {
                return .failure(.notFound)
            } else {
                return .failure(.ambiguous(contacts.prefix(4).map(fullName)))
            }
            let preferredLabels: Set<String> = [CNLabelPhoneNumberMobile, CNLabelPhoneNumberiPhone]
            if let phone = chosen.phoneNumbers.first(where: { preferredLabels.contains($0.label ?? "") }) ?? chosen.phoneNumbers.first {
                return .success((phone.value.stringValue, fullName(chosen)))
            }
            if let email = chosen.emailAddresses.first {
                return .success((String(email.value), fullName(chosen)))
            }
            return .failure(.notFound)
        }.value
    }

    enum RecipientError: Error {
        case contactsOff
        case notFound
        case ambiguous([String])
    }

    /// Runs after the user said yes at the risk gate.
    static func send(text: String, to recipient: String) async -> String {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return "There was nothing to send." }
        let target: (handle: String, display: String)
        switch await resolveRecipient(recipient) {
        case .success(let resolved):
            target = resolved
        case .failure(.contactsOff):
            return "I can't look up \(recipient) because Contacts isn't connected — connect it in Home, Settings, Connectors, or give me the number."
        case .failure(.notFound):
            return "I couldn't find \(recipient) in your contacts, so I didn't send anything."
        case .failure(.ambiguous(let names)):
            return "Several contacts match \(recipient) (\(names.joined(separator: ", "))) — tell me which one and I'll send it."
        }
        let script = [
            "on run argv",
            "set targetHandle to item 1 of argv",
            "set messageText to item 2 of argv",
            "tell application \"Messages\"",
            "try",
            "set targetService to 1st account whose service type = iMessage",
            "send messageText to participant targetHandle of targetService",
            "on error",
            "set targetService to 1st account whose service type = SMS",
            "send messageText to participant targetHandle of targetService",
            "end try",
            "end tell",
            "return \"ok\"",
            "end run",
        ]
        let output = await CompanionManager.runCommand(
            "/usr/bin/osascript",
            arguments: script.flatMap { ["-e", $0] } + [target.handle, message],
            timeoutSeconds: 20
        )
        guard output != nil else {
            BrainLog.line("messages: send FAILED (Messages refused or Automation permission missing)")
            return "Messages didn't send it — allow Clicky under System Settings, Privacy & Security, Automation, Messages, then try again."
        }
        BrainLog.line("messages: sent \(message.count) chars")
        return "Sent to \(target.display)."
    }
}
