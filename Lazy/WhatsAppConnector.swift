//
//  WhatsAppConnector.swift
//  Clicky
//
//  S3 — WhatsApp: read every chat and send messages.
//
//  READ: WhatsApp Desktop (the native Mac app, net.whatsapp.WhatsApp) keeps
//  its whole history in an unencrypted Core Data SQLite file:
//  ~/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/
//  ChatStorage.sqlite — ZWACHATSESSION (chats: ZPARTNERNAME, ZCONTACTJID,
//  ZSESSIONTYPE 0 = person, 1 = group), ZWAMESSAGE (ZTEXT, ZISFROMME,
//  ZMESSAGEDATE = seconds since 2001, ZMESSAGETYPE), ZWAGROUPMEMBER (who
//  said it in a group). Opened read-only, off the main actor. It sits in
//  another app's container, so macOS wants Full Disk Access (the same grant
//  Messages uses).
//
//  SEND: WhatsApp has no AppleScript dictionary, so sending uses its own
//  documented link — whatsapp://send?phone=<number>&text=<text> — which opens
//  the chat with the text in the box; Clicky then presses Return ONLY if
//  WhatsApp is the frontmost app, and confirms the send by watching the
//  database for the new outgoing message. Every send is behind the M5.3
//  yes/no gate (RiskGate: sending is risky by definition). Groups can be
//  read but not sent to (the link only takes a phone number).
//

import AppKit
import Contacts
import Foundation
import SQLite3

enum WhatsAppConnector {
    nonisolated static var databasePath: String {
        NSHomeDirectory() + "/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite"
    }

    nonisolated static let bundleIdentifier = "net.whatsapp.WhatsApp"

    nonisolated static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: databasePath)
    }

    /// One open(2): EPERM until Full Disk Access is granted.
    nonisolated static func hasAccess() -> Bool {
        let descriptor = open(databasePath, O_RDONLY)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }

    nonisolated static let accessHint =
        "WhatsApp needs Full Disk Access: System Settings → Privacy & Security → Full Disk Access → add Clicky (Lazy), then ask again."

    // MARK: - Database plumbing

    nonisolated private static func withDatabase<T>(path: String? = nil, _ body: (OpaquePointer) -> T?) -> T? {
        var database: OpaquePointer?
        guard sqlite3_open_v2(path ?? databasePath, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else {
            sqlite3_close(database)
            return nil
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 1500)
        return body(database)
    }

    nonisolated private static func query(
        _ database: OpaquePointer,
        _ sql: String,
        _ bindings: [Any] = [],
        row: (OpaquePointer) -> Void
    ) -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return false }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in bindings.enumerated() {
            let position = Int32(index + 1)
            if let text = value as? String {
                sqlite3_bind_text(statement, position, text, -1, transient)
            } else if let number = value as? Int64 {
                sqlite3_bind_int64(statement, position, number)
            } else if let number = value as? Int {
                sqlite3_bind_int64(statement, position, Int64(number))
            }
        }
        while sqlite3_step(statement) == SQLITE_ROW { row(statement) }
        return true
    }

    nonisolated private static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, column) else { return nil }
        let value = String(cString: pointer)
        return value.isEmpty ? nil : value
    }

    nonisolated struct Chat {
        let id: Int64
        let name: String
        let jid: String
        let isGroup: Bool
    }

    /// A person's international number (digits only) for a chat address.
    /// Most chats now use WhatsApp's privacy IDs ("…@lid") instead of the
    /// number, so those are translated through WhatsApp's own tables:
    /// LID.sqlite ZWAZACCOUNT first (measured: 122 of 127 privacy-ID chats on
    /// this Mac), then ContactsV2.sqlite ZWAADDRESSBOOKCONTACT.
    nonisolated static func phoneNumber(forJID jid: String) -> String? {
        if jid.hasSuffix("@s.whatsapp.net") {
            let digits = String(jid.split(separator: "@").first ?? "").filter(\.isNumber)
            return digits.count >= 7 ? digits : nil
        }
        guard jid.hasSuffix("@lid") else { return nil }
        let folder = (databasePath as NSString).deletingLastPathComponent
        let sources = [
            ("LID.sqlite", "SELECT ZPHONENUMBER FROM ZWAZACCOUNT WHERE ZIDENTIFIER = ? AND ZPHONENUMBER IS NOT NULL LIMIT 1"),
            ("ContactsV2.sqlite", "SELECT ZPHONENUMBER FROM ZWAADDRESSBOOKCONTACT WHERE ZLID = ? AND ZPHONENUMBER IS NOT NULL LIMIT 1"),
        ]
        for (file, sql) in sources {
            let found: String? = withDatabase(path: folder + "/" + file) { database -> String? in
                var number: String?
                _ = query(database, sql, [jid]) { statement in
                    number = text(statement, 0)?.filter(\.isNumber)
                }
                return number
            }
            if let found, found.count >= 7 { return found }
        }
        return nil
    }

    nonisolated private static func chats(_ database: OpaquePointer, limit: Int = 400) -> [Chat] {
        var result: [Chat] = []
        _ = query(database, """
        SELECT Z_PK, ZPARTNERNAME, ZCONTACTJID, ZSESSIONTYPE
        FROM ZWACHATSESSION
        WHERE ZSESSIONTYPE IN (0, 1) AND IFNULL(ZREMOVED, 0) = 0 AND IFNULL(ZHIDDEN, 0) = 0
        ORDER BY ZLASTMESSAGEDATE DESC LIMIT ?
        """, [limit]) { statement in
            let jid = text(statement, 2) ?? ""
            result.append(Chat(
                id: sqlite3_column_int64(statement, 0),
                name: text(statement, 1) ?? jid.split(separator: "@").first.map(String.init) ?? "unknown",
                jid: jid,
                isGroup: sqlite3_column_int(statement, 3) == 1
            ))
        }
        return result
    }

    /// Chats whose name contains the text, or whose number matches it.
    nonisolated private static func matchingChats(_ name: String, in database: OpaquePointer) -> [Chat] {
        let lowered = name.lowercased()
        let digits = name.filter(\.isNumber)
        let all = chats(database)
        // S6 — a person's own chat before any group that merely contains
        // their name ("Kofi" must open the chat WITH Kofi, not the busiest
        // group called "Kofi's birthday"); recency orders within each kind.
        func peopleFirst(_ chats: [Chat]) -> [Chat] {
            chats.filter { !$0.isGroup } + chats.filter(\.isGroup)
        }
        let exact = all.filter { $0.name.lowercased() == lowered }
        if !exact.isEmpty { return peopleFirst(exact) }
        return peopleFirst(all.filter { chat in
            chat.name.lowercased().contains(lowered)
                || (digits.count >= 7 && chat.jid.contains(String(digits.suffix(9))))
        })
    }

    nonisolated private static func label(forMessageType type: Int32) -> String? {
        switch type {
        case 1: return "[photo]"
        case 2: return "[video]"
        case 3: return "[voice note]"
        case 4: return "[contact card]"
        case 5: return "[location]"
        case 8: return "[document]"
        case 15: return "[sticker]"
        default: return nil
        }
    }

    nonisolated struct Message {
        let chatName: String
        let sender: String
        let date: Date
        let text: String
    }

    nonisolated private static func messages(
        _ database: OpaquePointer,
        whereClause: String,
        bindings: [Any],
        limit: Int
    ) -> [Message] {
        var result: [Message] = []
        _ = query(database, """
        SELECT s.ZPARTNERNAME, s.ZSESSIONTYPE, m.ZISFROMME, m.ZMESSAGEDATE, m.ZTEXT, m.ZMESSAGETYPE,
               gm.ZCONTACTNAME, pp.ZPUSHNAME, gm.ZMEMBERJID, mi.ZTITLE
        FROM ZWAMESSAGE m
        JOIN ZWACHATSESSION s ON s.Z_PK = m.ZCHATSESSION
        LEFT JOIN ZWAGROUPMEMBER gm ON gm.Z_PK = m.ZGROUPMEMBER
        LEFT JOIN ZWAPROFILEPUSHNAME pp ON pp.ZJID = gm.ZMEMBERJID
        LEFT JOIN ZWAMEDIAITEM mi ON mi.Z_PK = m.ZMEDIAITEM
        WHERE m.ZMESSAGETYPE IN (0, 1, 2, 3, 4, 5, 7, 8, 15) AND (\(whereClause))
        ORDER BY m.ZMESSAGEDATE DESC LIMIT ?
        """, bindings + [limit]) { statement in
            let typeLabel = label(forMessageType: sqlite3_column_int(statement, 5))
            // S6 — photo/video/document captions (and document names) live in
            // ZWAMEDIAITEM.ZTITLE, not ZTEXT; without them a captioned photo
            // read as a bare "[photo]".
            let caption = text(statement, 9)
            let body: String
            if let raw = text(statement, 4) {
                body = typeLabel.map { "\($0) \(raw)" } ?? raw
            } else if let caption, let typeLabel {
                body = "\(typeLabel) \(caption)"
            } else {
                body = typeLabel ?? ""
            }
            guard !body.isEmpty else { return }
            let isGroup = sqlite3_column_int(statement, 1) == 1
            let chatName = text(statement, 0) ?? "a chat"
            let sender: String
            if sqlite3_column_int(statement, 2) == 1 {
                sender = "me"
            } else if isGroup {
                // S7 — ZWAMESSAGE.ZPUSHNAME and ZWAGROUPMEMBER.ZFIRSTNAME are
                // ENCODED in current WhatsApp builds (they read as "abc…=");
                // ZCONTACTNAME is usually blank. The plain display name lives
                // in ZWAPROFILEPUSHNAME (keyed by the member's address —
                // measured: 1,323 of 1,399 recent group messages), then the
                // member's phone number, never the encoded fields.
                func nonEmpty(_ column: Int32) -> String? {
                    guard let value = text(statement, column)?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
                    return value
                }
                sender = nonEmpty(6) ?? nonEmpty(7)
                    ?? nonEmpty(8).flatMap { phoneNumber(forJID: $0).map { "+\($0)" } } ?? "someone"
            } else {
                sender = chatName
            }
            result.append(Message(
                chatName: chatName,
                sender: sender,
                date: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, 3)),
                text: body
            ))
        }
        return result
    }

    nonisolated private static func format(_ messages: [Message], showChat: Bool) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE d MMM h:mm a"
        return messages.map { message in
            var prefix = "\(formatter.string(from: message.date)) · \(message.sender)"
            if showChat && message.sender != message.chatName { prefix += " · in \(message.chatName)" }
            return "- \(prefix): \(message.text.replacingOccurrences(of: "\n", with: " ").prefix(400))"
        }.joined(separator: "\n")
    }

    // MARK: - Read API (the chat brain's `whatsapp` tool)

    nonisolated static func lookup(contact: String, query searchText: String) async -> (text: String, isError: Bool) {
        guard isInstalled else { return ("WhatsApp Desktop doesn't seem to be set up on this Mac.", true) }
        guard hasAccess() else { return (accessHint, true) }
        return await Task.detached(priority: .userInitiated) { () -> (String, Bool) in
            withDatabase { database -> (String, Bool) in
                if !contact.isEmpty {
                    let found = matchingChats(contact, in: database)
                    guard let chat = found.first else {
                        return ("no WhatsApp chat matches \"\(contact)\".", false)
                    }
                    var header = "WhatsApp chat with \(chat.name)\(chat.isGroup ? " (group)" : "") — oldest first, newest last:"
                    if found.count > 1 {
                        header += " (also matching: \(found.dropFirst().prefix(4).map(\.name).joined(separator: ", ")))"
                    }
                    let recent = messages(database, whereClause: "m.ZCHATSESSION = ?", bindings: [chat.id], limit: 30)
                    guard !recent.isEmpty else { return ("\(header)\n- no messages yet.", false) }
                    return (header + "\n" + format(recent.reversed(), showChat: false), false)
                }
                if !searchText.isEmpty {
                    let hits = messages(database, whereClause: "m.ZTEXT LIKE ?", bindings: ["%\(searchText)%"], limit: 15)
                    guard !hits.isEmpty else { return ("no WhatsApp messages mention \"\(searchText)\".", false) }
                    return ("WhatsApp messages mentioning \"\(searchText)\" (newest first):\n" + format(hits, showChat: true), false)
                }
                // S7 — ZWACHATSESSION.ZLASTMESSAGETEXT is an ENCODED preview
                // in current WhatsApp builds (a run of letters/digits/slashes,
                // measured on every recent chat here), and pinned chats carry
                // a far-future ZLASTMESSAGEDATE (year 9026). That preview is
                // what the brain read back as "the messages are encoded".
                // Each chat's newest REAL message row is used instead, and
                // chats are re-ordered by that message's actual date.
                let candidates = chats(database, limit: 30)
                let newest: [(chat: Chat, message: Message)] = candidates.compactMap { chat in
                    messages(database, whereClause: "m.ZCHATSESSION = ?", bindings: [chat.id], limit: 1)
                        .first.map { (chat, $0) }
                }
                let recentChats = newest.sorted { $0.message.date > $1.message.date }.prefix(12)
                guard !recentChats.isEmpty else { return ("no WhatsApp chats yet.", false) }
                let formatter = DateFormatter()
                formatter.dateFormat = "EEE d MMM h:mm a"
                let lines = recentChats.map { entry in
                    let who = entry.message.sender == entry.chat.name ? "" : "\(entry.message.sender): "
                    return "- \(entry.chat.name)\(entry.chat.isGroup ? " (group)" : "") · \(formatter.string(from: entry.message.date)): \(who)\(entry.message.text.replacingOccurrences(of: "\n", with: " ").prefix(200))"
                }
                return ("most recent WhatsApp chats (last message in each):\n" + lines.joined(separator: "\n"), false)
            } ?? ("couldn't open the WhatsApp database.", true)
        }.value
    }

    // MARK: - Send

    nonisolated enum RecipientError: Error {
        case notFound
        case group(String)
        case ambiguous([String])
        case localNumber
        case noNumber(String)
    }

    /// A WhatsApp chat by name (WhatsApp's own names first), a typed
    /// international number, or a Contacts number written with +country code.
    nonisolated static func resolveRecipient(_ recipient: String) async -> Result<(number: String, display: String, jid: String?), RecipientError> {
        let trimmed = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = trimmed.filter(\.isNumber)
        let looksLikeNumber = digits.count >= 7 && trimmed.filter(\.isLetter).isEmpty
        if looksLikeNumber {
            if trimmed.hasPrefix("+") || trimmed.hasPrefix("00") {
                return .success((trimmed.hasPrefix("00") ? String(digits.dropFirst(2)) : digits, trimmed, nil))
            }
            // A local number ("024…") can still match a chat's number.
        }
        let fromChats: Result<(number: String, display: String, jid: String?), RecipientError>? = await Task.detached(priority: .userInitiated) {
            withDatabase { database -> Result<(number: String, display: String, jid: String?), RecipientError> in
                let found = matchingChats(trimmed, in: database)
                let people = found.filter { !$0.isGroup }
                if people.count == 1 {
                    guard let number = phoneNumber(forJID: people[0].jid) else { return .failure(.noNumber(people[0].name)) }
                    return .success((number, people[0].name, people[0].jid))
                }
                if people.count > 1 {
                    return .failure(.ambiguous(people.prefix(4).map(\.name)))
                }
                if let group = found.first(where: \.isGroup) {
                    return .failure(.group(group.name))
                }
                return .failure(.notFound)
            }
        }.value
        switch fromChats {
        case .success?, .failure(.ambiguous)?, .failure(.group)?, .failure(.noNumber)?:
            return fromChats!
        default:
            break
        }
        if looksLikeNumber { return .failure(.localNumber) }

        // Contacts fallback: only numbers that carry a country code can be
        // turned into a WhatsApp address without guessing.
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { return .failure(.notFound) }
        return await Task.detached(priority: .userInitiated) { () -> Result<(number: String, display: String, jid: String?), RecipientError> in
            let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactPhoneNumbersKey] as [CNKeyDescriptor]
            let contacts = ((try? CNContactStore().unifiedContacts(
                matching: CNContact.predicateForContacts(matchingName: trimmed), keysToFetch: keys
            )) ?? []).filter { !$0.phoneNumbers.isEmpty }
            guard contacts.count == 1, let contact = contacts.first else {
                return contacts.isEmpty ? .failure(.notFound)
                    : .failure(.ambiguous(contacts.prefix(4).map { "\($0.givenName) \($0.familyName)" }))
            }
            let name = [contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " ")
            for phone in contact.phoneNumbers {
                let raw = phone.value.stringValue.trimmingCharacters(in: .whitespaces)
                if raw.hasPrefix("+") { return .success((raw.filter(\.isNumber), name, nil)) }
            }
            return .failure(.localNumber)
        }.value
    }

    /// Newest outgoing message id + count of outgoing rows for a number,
    /// so a send can be confirmed from the database itself.
    nonisolated private static func newestOutgoingPrimaryKey() -> Int64 {
        withDatabase { database -> Int64 in
            var newest: Int64 = 0
            _ = query(database, "SELECT IFNULL(MAX(Z_PK), 0) FROM ZWAMESSAGE WHERE ZISFROMME = 1") { statement in
                newest = sqlite3_column_int64(statement, 0)
            }
            return newest
        } ?? 0
    }

    nonisolated private static func sentSince(_ primaryKey: Int64, toNumber number: String, jid: String?, messageText: String) -> Bool {
        withDatabase { database -> Bool in
            var found = false
            _ = query(database, """
            SELECT m.ZTEXT FROM ZWAMESSAGE m JOIN ZWACHATSESSION s ON s.Z_PK = m.ZCHATSESSION
            WHERE m.ZISFROMME = 1 AND m.Z_PK > ? AND (s.ZCONTACTJID = ? OR s.ZCONTACTJID LIKE ?)
            """, [primaryKey, jid ?? "", "%\(String(number.suffix(9)))@%"]) { statement in
                let sent = text(statement, 0) ?? ""
                if sent.trimmingCharacters(in: .whitespacesAndNewlines) == messageText.trimmingCharacters(in: .whitespacesAndNewlines) {
                    found = true
                }
            }
            return found
        } ?? false
    }

    /// Runs after the user said yes at the risk gate.
    static func send(text: String, to recipient: String) async -> String {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return "There was nothing to send." }
        guard isInstalled else { return "WhatsApp Desktop isn't set up on this Mac." }
        guard hasAccess() else {
            return "I need Full Disk Access to find your WhatsApp chats — add Clicky in System Settings, Privacy & Security, Full Disk Access."
        }
        let target: (number: String, display: String, jid: String?)
        switch await resolveRecipient(recipient) {
        case .success(let resolved):
            target = resolved
        case .failure(.notFound):
            return "I couldn't find \(recipient) in WhatsApp, so I didn't send anything."
        case .failure(.group(let name)):
            return "\(name) is a WhatsApp group — I can read groups but can only send to a person for now."
        case .failure(.ambiguous(let names)):
            return "Several WhatsApp chats match \(recipient) (\(names.joined(separator: ", "))) — tell me which one."
        case .failure(.localNumber):
            return "I need \(recipient)'s number with the country code (like +233…) to send on WhatsApp."
        case .failure(.noNumber(let name)):
            return "WhatsApp hides \(name)'s number from me, so I can't open that chat to send — give me their number with the country code."
        }

        var components = URLComponents()
        components.scheme = "whatsapp"
        components.host = "send"
        components.queryItems = [
            URLQueryItem(name: "phone", value: target.number),
            URLQueryItem(name: "text", value: message),
        ]
        guard let url = components.url else { return "Couldn't build the WhatsApp link." }

        let before = await Task.detached { newestOutgoingPrimaryKey() }.value
        NSWorkspace.shared.open(url)

        // Wait for WhatsApp to come to the front with the chat open.
        var isFront = false
        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleIdentifier {
                isFront = true
                break
            }
        }
        guard isFront else {
            BrainLog.line("whatsapp: send aborted — WhatsApp never came to the front")
            return "WhatsApp didn't open, so nothing was sent."
        }
        // S7 — pressing Return blind was not enough: on this Mac the posted
        // Return landed while WhatsApp's chat box was not the keyboard focus,
        // so the text sat in the box unsent (brain.log 2026-11-30 12:42
        // "Return pressed but no outgoing row appeared"). Now Clicky reads
        // WhatsApp's own controls through Accessibility: it waits until the
        // chat box really holds the message, presses the Send button, and
        // only if the text is STILL in the box focuses the box and presses
        // Return. The box emptying (or the database row) is the proof — a
        // second attempt never runs once the text has left the box, so
        // nothing can go out twice.
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        var state = WhatsAppUI.State()
        for _ in 0..<20 {
            state = await WhatsAppUI.run(pid: pid, message: message, action: .inspect)
            if state.composerHoldsMessage { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        BrainLog.line("whatsapp: chat box \(state.composerFound ? (state.composerHoldsMessage ? "holds the draft" : "found, draft not seen") : "not found"), send button \(state.sendButtonFound ? "found" : "not found")")

        let number = target.number
        let jid = target.jid
        func confirmed(withinSeconds seconds: Double) async -> Bool {
            let polls = Int(seconds / 0.4)
            for _ in 0..<max(1, polls) {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if await Task.detached(operation: { sentSince(before, toNumber: number, jid: jid, messageText: message) }).value {
                    return true
                }
                if state.composerFound,
                   !(await WhatsAppUI.run(pid: pid, message: message, action: .inspect).composerHoldsMessage) {
                    return true
                }
            }
            return false
        }

        // Attempt 1: the Send button.
        if state.sendButtonFound, state.composerHoldsMessage {
            let pressed = await WhatsAppUI.run(pid: pid, message: message, action: .pressSend)
            if pressed.actionSucceeded, await confirmed(withinSeconds: 3.2) {
                BrainLog.line("whatsapp: sent \(message.count) chars via the Send button")
                return "Sent to \(target.display) on WhatsApp."
            }
        }

        // Attempt 2 (only while the text is still in the box): focus the box,
        // then Return — and only if WhatsApp is still in front.
        if state.composerFound {
            let still = await WhatsAppUI.run(pid: pid, message: message, action: .inspect)
            guard still.composerHoldsMessage else {
                BrainLog.line("whatsapp: sent \(message.count) chars (chat box emptied)")
                return "Sent to \(target.display) on WhatsApp."
            }
            _ = await WhatsAppUI.run(pid: pid, message: message, action: .focusComposer)
            try? await Task.sleep(nanoseconds: 150_000_000)
        } else {
            // No readable chat box (older WhatsApp): the original behaviour.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleIdentifier else {
            return "WhatsApp lost focus before I could send — the message is waiting in the chat box."
        }
        pressReturn()
        if await confirmed(withinSeconds: 6.4) {
            BrainLog.line("whatsapp: sent \(message.count) chars via Return")
            return "Sent to \(target.display) on WhatsApp."
        }
        BrainLog.line("whatsapp: send not confirmed — Send button \(state.sendButtonFound ? "pressed" : "missing"), Return pressed, draft still in the box")
        return "I put the message in your WhatsApp chat with \(target.display) but WhatsApp didn't send it — it's waiting in the box; press Return to send it."
    }

    /// Return key, posted only while WhatsApp is frontmost (checked by the
    /// caller right before) — it can never land in another app.
    private static func pressReturn() {
        let source = CGEventSource(stateID: .hidSystemState)
        let returnKey: CGKeyCode = 36
        CGEvent(keyboardEventSource: source, virtualKey: returnKey, keyDown: true)?.post(tap: .cghidEventTap)
        CGEvent(keyboardEventSource: source, virtualKey: returnKey, keyDown: false)?.post(tap: .cghidEventTap)
    }
}

/// S7 — WhatsApp's controls through Accessibility (Clicky already holds the
/// Accessibility grant). Every call re-finds the elements on a background
/// thread with a 1.5 s per-message timeout and a 2.5 s walk budget, so a busy
/// WhatsApp can never stall the main thread, and no AX handle ever crosses
/// threads. Reads labels and the chat box's text only to match the draft —
/// nothing is logged except found / not found.
nonisolated enum WhatsAppUI {
    enum Action: Sendable { case inspect, pressSend, focusComposer }

    struct State: Sendable {
        var composerFound = false
        var composerHoldsMessage = false
        var sendButtonFound = false
        var actionSucceeded = false
    }

    static func run(pid: pid_t, message: String, action: Action) async -> State {
        guard pid > 0 else { return State() }
        return await Task.detached(priority: .userInitiated) {
            perform(pid: pid, message: message, action: action)
        }.value
    }

    private static func normalized(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return value
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        guard let positionValue = attribute(element, kAXPositionAttribute),
              let sizeValue = attribute(element, kAXSizeAttribute),
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(positionValue as! AXValue, .cgPoint, &origin)
        AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }

    /// "send" as a whole label word, but never the voice-note / sticker /
    /// attachment buttons that also sit beside the chat box.
    private static func isSendLabel(_ label: String) -> Bool {
        let lowered = label.lowercased()
        guard !lowered.isEmpty else { return false }
        for excluded in ["voice", "record", "audio", "sticker", "attach", "emoji", "gif", "camera", "photo", "invite", "location", "contact"] where lowered.contains(excluded) {
            return false
        }
        let words = lowered.split(whereSeparator: { !$0.isLetter })
        return words.first == "send" || lowered == "send" || lowered.hasSuffix("send button") || lowered.contains("send message")
    }

    private static func perform(pid: pid_t, message: String, action: Action) -> State {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.5)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        var windows: [AXUIElement] = []
        if let focused = attribute(app, kAXFocusedWindowAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID() {
            windows.append(focused as! AXUIElement)
        }
        if let all = attribute(app, kAXWindowsAttribute) as? [AXUIElement] {
            windows.append(contentsOf: all.prefix(3))
        }

        let draft = String(normalized(message).prefix(40))
        let deadline = Date().addingTimeInterval(2.5)
        var visited = 0
        var composers: [(element: AXUIElement, holds: Bool, frame: CGRect?)] = []
        var buttons: [(element: AXUIElement, frame: CGRect?)] = []

        func walk(_ element: AXUIElement, depth: Int) {
            visited += 1
            guard visited < 5000, depth < 45, Date() < deadline else { return }
            let role = attribute(element, kAXRoleAttribute) as? String ?? ""
            if role == kAXTextAreaRole || role == kAXTextFieldRole {
                let value = attribute(element, kAXValueAttribute) as? String ?? ""
                let holds = !draft.isEmpty && normalized(value).contains(draft)
                composers.append((element, holds, frame(element)))
            } else if role == kAXButtonRole {
                let labels = [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute, "AXIdentifier"]
                    .compactMap { attribute(element, $0) as? String }
                if labels.contains(where: isSendLabel) {
                    buttons.append((element, frame(element)))
                }
            }
            if let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] {
                for child in children { walk(child, depth: depth + 1) }
            }
        }
        for window in windows where Date() < deadline { walk(window, depth: 0) }

        var state = State()
        let composer = composers.first(where: \.holds) ?? composers.last
        state.composerFound = composer != nil
        state.composerHoldsMessage = composer?.holds ?? false

        // The Send button nearest the chat box (it sits on the box's row).
        let button: AXUIElement? = {
            guard let composerFrame = composer?.frame else { return buttons.last?.element }
            return buttons.min { first, second in
                distance(first.frame, composerFrame) < distance(second.frame, composerFrame)
            }?.element
        }()
        state.sendButtonFound = button != nil

        switch action {
        case .inspect:
            break
        case .pressSend:
            if let button, state.composerHoldsMessage {
                state.actionSucceeded = AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
            }
        case .focusComposer:
            if let element = composer?.element {
                state.actionSucceeded = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
            }
        }
        return state
    }

    private static func distance(_ frame: CGRect?, _ target: CGRect) -> CGFloat {
        guard let frame else { return .greatestFiniteMagnitude }
        return hypot(frame.midX - target.maxX, frame.midY - target.midY)
    }
}
