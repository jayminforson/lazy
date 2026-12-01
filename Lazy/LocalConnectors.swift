//
//  LocalConnectors.swift
//  Clicky
//
//  C10 — connectors to the Mac's own apps: Calendar, Reminders, Contacts,
//  Notes and the music player (Spotify / Music). All local: no account, no
//  key, no network — macOS asks for permission once per app (rule 2 holds:
//  credentials stay exactly two).
//
//  Two halves:
//  • READ — `LocalConnectors.contextBlock(for:)` runs on the chat path. Only
//    when the message actually asks about one of these (cue words), it
//    fetches a small slice of real data and appends it to the user turn.
//    No cue = zero bytes and zero work, so ordinary turns are unchanged
//    (the same invariant mail awareness, skills and memory hold).
//  • WRITE — three instant actions the brain can tag:
//    [TASK:event …], [TASK:reminder …], [TASK:note …] (parsed in
//    CompanionManager+Actions, executed here).
//
//  Every read and write runs off the main actor: EventKit, Contacts and
//  osascript can each block for a moment, and the main thread must never
//  wait on them (the C9/M7.3 lesson).
//

import AppKit
import Combine
import Contacts
import EventKit
import Foundation

// MARK: - Connector catalog + status (UI)

nonisolated enum LocalConnector: String, CaseIterable, Identifiable {
    case calendar, reminders, contacts, notes, music, messages, whatsapp

    var id: String { rawValue }

    var title: String {
        switch self {
        case .calendar: return "Calendar"
        case .reminders: return "Reminders"
        case .contacts: return "Contacts"
        case .notes: return "Notes"
        case .music: return "Music & Spotify"
        case .messages: return "Messages"
        case .whatsapp: return "WhatsApp"
        }
    }

    var systemImage: String {
        switch self {
        case .calendar: return "calendar"
        case .reminders: return "checklist"
        case .contacts: return "person.crop.circle"
        case .notes: return "note.text"
        case .music: return "music.note"
        case .messages: return "message.fill"
        case .whatsapp: return "bubble.left.and.bubble.right.fill"
        }
    }

    var tint: String {
        switch self {
        case .calendar: return "#EF4444"
        case .reminders: return "#F59E0B"
        case .contacts: return "#8B5CF6"
        case .notes: return "#EAB308"
        case .music: return "#22C55E"
        case .messages: return "#34C759"
        case .whatsapp: return "#25D366"
        }
    }

    /// What Clicky can do with it — shown under the name in Settings.
    var detail: String {
        switch self {
        case .calendar: return "Answers \"what's on today?\" and adds events."
        case .reminders: return "Reads your Reminders lists and adds new ones."
        case .contacts: return "Looks up numbers, emails and birthdays by name."
        case .notes: return "Searches Apple Notes and creates new notes."
        case .music: return "Knows what's playing in Spotify or Music."
        case .messages: return "Reads your iMessages and texts; sends one after you say yes."
        case .whatsapp: return "Reads every WhatsApp chat; sends a message after you say yes."
        }
    }

    /// Opt-in flag for the two Automation connectors (Notes, Music), whose
    /// macOS permission can't be read without sending an event.
    var optInDefaultsKey: String { "clickyConnector_\(rawValue)" }
}

nonisolated enum LocalConnectorStatus: Equatable {
    case notConnected
    case connected
    case denied
}

@MainActor
final class LocalConnectorsManager: ObservableObject {
    @Published private(set) var statuses: [LocalConnector: LocalConnectorStatus] = [:]
    @Published private(set) var connecting: Set<LocalConnector> = []
    @Published private(set) var lastMessage: String?

    init() {
        refresh()
    }

    func status(of connector: LocalConnector) -> LocalConnectorStatus {
        statuses[connector] ?? .notConnected
    }

    var connectedConnectors: [LocalConnector] {
        LocalConnector.allCases.filter { status(of: $0) == .connected }
    }

    /// Cheap: class-level authorization reads + two defaults reads.
    func refresh() {
        var next: [LocalConnector: LocalConnectorStatus] = [:]
        for connector in LocalConnector.allCases {
            next[connector] = LocalConnectors.status(of: connector)
        }
        if next != statuses { statuses = next }
    }

    /// Asks macOS for access (the system prompt appears once); for Notes and
    /// Music it sends one harmless Apple Event, which is what triggers the
    /// Automation prompt.
    func connect(_ connector: LocalConnector) async {
        guard !connecting.contains(connector) else { return }
        connecting.insert(connector)
        defer {
            connecting.remove(connector)
            refresh()
        }
        let result = await LocalConnectors.requestAccess(to: connector)
        lastMessage = result
        BrainLog.line("connectors: \(connector.rawValue) → \(result)")
    }

    /// Notes / Music: just stop using them. Calendar / Contacts / Reminders
    /// can only be revoked by macOS, so this opens the right privacy pane.
    func disconnect(_ connector: LocalConnector) {
        switch connector {
        case .messages:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                NSWorkspace.shared.open(url)
            }
        case .whatsapp:
            UserDefaults.standard.set(false, forKey: connector.optInDefaultsKey)
            BrainLog.line("connectors: whatsapp turned off")
            refresh()
        case .notes, .music:
            UserDefaults.standard.set(false, forKey: connector.optInDefaultsKey)
            BrainLog.line("connectors: \(connector.rawValue) turned off")
            refresh()
        case .calendar, .reminders, .contacts:
            let pane: String
            switch connector {
            case .calendar: pane = "Privacy_Calendars"
            case .reminders: pane = "Privacy_Reminders"
            default: pane = "Privacy_Contacts"
            }
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                NSWorkspace.shared.open(url)
            }
        }
    }
}

// MARK: - Engine (nonisolated: never runs on the main actor)

enum LocalConnectors {
    /// One shared store — EventKit wants a single long-lived instance. Only
    /// touched from detached tasks; EKEventStore is safe to read from any
    /// thread.
    nonisolated(unsafe) private static let eventStore = EKEventStore()

    // MARK: Status / access

    nonisolated static func status(of connector: LocalConnector) -> LocalConnectorStatus {
        switch connector {
        case .calendar:
            return eventKitStatus(EKEventStore.authorizationStatus(for: .event))
        case .reminders:
            return eventKitStatus(EKEventStore.authorizationStatus(for: .reminder))
        case .contacts:
            switch CNContactStore.authorizationStatus(for: .contacts) {
            case .authorized: return .connected
            case .denied, .restricted: return .denied
            default: return .notConnected
            }
        case .notes, .music:
            return UserDefaults.standard.bool(forKey: connector.optInDefaultsKey) ? .connected : .notConnected
        case .messages:
            // Full Disk Access can't be requested — only checked.
            return MessagesConnector.hasAccess() ? .connected : .notConnected
        case .whatsapp:
            // Probed only after the user pressed Connect: opening another
            // app's container can raise macOS's "data from other apps"
            // prompt, which must never appear just because Settings opened.
            guard UserDefaults.standard.bool(forKey: connector.optInDefaultsKey) else { return .notConnected }
            return WhatsAppConnector.hasAccess() ? .connected : .denied
        }
    }

    nonisolated private static func eventKitStatus(_ status: EKAuthorizationStatus) -> LocalConnectorStatus {
        switch status {
        case .fullAccess: return .connected
        case .denied, .restricted, .writeOnly: return .denied
        default: return .notConnected
        }
    }

    nonisolated static func isConnected(_ connector: LocalConnector) -> Bool {
        status(of: connector) == .connected
    }

    /// Returns a short human line describing the outcome.
    nonisolated static func requestAccess(to connector: LocalConnector) async -> String {
        switch connector {
        case .calendar, .reminders:
            do {
                let granted = connector == .calendar
                    ? try await eventStore.requestFullAccessToEvents()
                    : try await eventStore.requestFullAccessToReminders()
                return granted
                    ? "\(connector.title) connected."
                    : "macOS said no — allow Clicky in System Settings → Privacy & Security → \(connector.title)."
            } catch {
                return "Couldn't ask for \(connector.title) access: \(error.localizedDescription)"
            }
        case .contacts:
            do {
                let granted = try await CNContactStore().requestAccess(for: .contacts)
                return granted
                    ? "Contacts connected."
                    : "macOS said no — allow Clicky in System Settings → Privacy & Security → Contacts."
            } catch {
                return "Couldn't ask for Contacts access: \(error.localizedDescription)"
            }
        case .notes:
            let probe = await runAppleScript(["tell application \"Notes\" to count notes"], timeout: 30)
            guard probe != nil else {
                return "Notes didn't answer — allow Clicky under System Settings → Privacy & Security → Automation → Notes."
            }
            UserDefaults.standard.set(true, forKey: connector.optInDefaultsKey)
            return "Notes connected."
        case .music:
            // Probe whichever player is running; with none running the
            // permission prompt simply comes later, on first use.
            if let player = runningPlayerName() {
                let probe = await runAppleScript(["tell application \"\(player)\" to get player state"], timeout: 30)
                guard probe != nil else {
                    return "\(player) didn't answer — allow Clicky under System Settings → Privacy & Security → Automation → \(player)."
                }
            }
            UserDefaults.standard.set(true, forKey: connector.optInDefaultsKey)
            return "Music & Spotify connected."
        case .messages:
            if MessagesConnector.hasAccess() { return "Messages connected." }
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                NSWorkspace.shared.open(url)
            }
            await MainActor.run { WindowPositionManager.revealAppInFinder() }
            return "Add Clicky (Lazy — shown in Finder) to Full Disk Access with the + button, then come back. Sending also asks once to control Messages."
        case .whatsapp:
            guard WhatsAppConnector.isInstalled else {
                return "WhatsApp Desktop isn't set up on this Mac — install it from the App Store and sign in first."
            }
            UserDefaults.standard.set(true, forKey: connector.optInDefaultsKey)
            if WhatsAppConnector.hasAccess() { return "WhatsApp connected." }
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                NSWorkspace.shared.open(url)
            }
            await MainActor.run { WindowPositionManager.revealAppInFinder() }
            return "Add Clicky (Lazy — shown in Finder) to Full Disk Access with the + button, then come back."
        }
    }

    // MARK: READ — the chat-path context block

    /// The connected-apps context for one message, or nil (zero bytes) when
    /// the message doesn't ask about any of them.
    nonisolated static func contextBlock(for message: String) async -> String? {
        let lowered = message.lowercased()
        var sections: [String] = []
        var unconnected: [LocalConnector] = []

        if mentions(calendarCues, in: lowered) {
            if isConnected(.calendar) {
                sections.append(await calendarSection(for: lowered))
            } else if !UserDefaults.standard.bool(forKey: GoogleWorkspace.connectedDefaultsKey) {
                // Google Calendar (C11) answers instead when it's connected.
                unconnected.append(.calendar)
            }
        }
        if mentions(reminderCues, in: lowered) {
            if isConnected(.reminders) {
                sections.append(await remindersSection())
            } else {
                unconnected.append(.reminders)
            }
        }
        if mentions(contactCues, in: lowered) {
            if isConnected(.contacts) {
                if let section = await contactsSection(for: message) { sections.append(section) }
            } else {
                unconnected.append(.contacts)
            }
        }
        if mentions(notesCues, in: lowered) {
            if isConnected(.notes) {
                if let section = await notesSection(for: message) { sections.append(section) }
            } else {
                unconnected.append(.notes)
            }
        }
        if mentions(musicCues, in: lowered) {
            if isConnected(.music) {
                sections.append(await nowPlayingSection())
            } else {
                unconnected.append(.music)
            }
        }

        if !unconnected.isEmpty {
            let names = unconnected.map(\.title).joined(separator: ", ")
            sections.append("not connected yet: \(names) — if the answer needs it, tell the user to turn it on in Home → Settings → Connectors (don't guess its contents).")
        }
        guard !sections.isEmpty else { return nil }
        let block = "connected apps on this Mac (live data, read just now — trust it over memory):\n"
            + sections.joined(separator: "\n\n")
        BrainLog.line("connectors: context \(block.utf8.count) bytes (\(sections.count) section(s))")
        return block
    }

    nonisolated static let calendarCues = [
        "calendar", "schedule", "meeting", "agenda", "appointment", "event",
        "am i free", "am i busy", "what's on", "whats on", "what is on", "do i have anything",
        "plans today", "plans tomorrow", "plans this week",
    ]
    nonisolated private static let reminderCues = ["reminders", "reminder list", "reminders app", "my reminder"]
    nonisolated private static let contactCues = [
        "phone number", "number for", "'s number", "’s number", "email address", "email for",
        "'s email", "’s email", "contact", "address for", "'s address", "birthday",
    ]
    nonisolated private static let notesCues = [
        "my notes", "apple notes", "notes app", "in notes", "in my notes", "a note about",
        "note called", "note titled", "the note", "my note",
    ]
    nonisolated private static let musicCues = [
        "what's playing", "whats playing", "what is playing", "what song", "this song",
        "current song", "currently playing", "who sings", "what am i listening", "song is this",
    ]

    nonisolated static func mentions(_ cues: [String], in lowered: String) -> Bool {
        cues.contains { lowered.contains($0) }
    }

    // MARK: Calendar

    /// The window a calendar question is about: "next week", "this week",
    /// "tomorrow", else today + tomorrow. Shared with the Google connector.
    nonisolated static func calendarRange(for lowered: String) -> (start: Date, end: Date, label: String) {
        let calendar = Calendar.current
        let now = Date()
        let startOfToday = calendar.startOfDay(for: now)
        if lowered.contains("next week") {
            let start = calendar.date(byAdding: .day, value: 7, to: startOfToday) ?? now
            return (start, calendar.date(byAdding: .day, value: 7, to: start) ?? now, "the 7 days after this week")
        } else if lowered.contains("week") {
            return (startOfToday, calendar.date(byAdding: .day, value: 7, to: startOfToday) ?? now, "the next 7 days")
        } else if lowered.contains("tomorrow") {
            let start = calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? now
            return (start, calendar.date(byAdding: .day, value: 1, to: start) ?? now, "tomorrow")
        }
        return (startOfToday, calendar.date(byAdding: .day, value: 2, to: startOfToday) ?? now, "today and tomorrow")
    }

    nonisolated static func calendarSection(for lowered: String) async -> String {
        let (start, end, label) = calendarRange(for: lowered)
        let lines: [String] = await Task.detached(priority: .userInitiated) {
            let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: nil)
            let events = eventStore.events(matching: predicate)
                .sorted { $0.startDate < $1.startDate }
                .prefix(15)
            let dayFormatter = DateFormatter()
            dayFormatter.dateFormat = "EEE d MMM"
            let timeFormatter = DateFormatter()
            timeFormatter.dateFormat = "h:mm a"
            return events.map { event in
                let day = dayFormatter.string(from: event.startDate)
                let when = event.isAllDay
                    ? "\(day), all day"
                    : "\(day) \(timeFormatter.string(from: event.startDate))–\(timeFormatter.string(from: event.endDate))"
                var line = "- \(when): \(event.title ?? "(untitled)")"
                if let location = event.location, !location.isEmpty {
                    line += " @ \(location.prefix(60))"
                }
                if let calendarTitle = event.calendar?.title {
                    line += " [\(calendarTitle)]"
                }
                return line
            }
        }.value

        if lines.isEmpty {
            return "calendar (\(label)): nothing scheduled."
        }
        return "calendar (\(label)):\n" + lines.joined(separator: "\n")
    }

    // MARK: Reminders

    nonisolated static func remindersSection() async -> String {
        let lines: [String] = await withCheckedContinuation { continuation in
            let predicate = eventStore.predicateForIncompleteReminders(
                withDueDateStarting: nil, ending: nil, calendars: nil
            )
            eventStore.fetchReminders(matching: predicate) { reminders in
                let formatter = DateFormatter()
                formatter.dateFormat = "EEE d MMM h:mm a"
                let calendar = Calendar.current
                let sorted = (reminders ?? []).sorted { left, right in
                    let leftDue = left.dueDateComponents.flatMap { calendar.date(from: $0) } ?? .distantFuture
                    let rightDue = right.dueDateComponents.flatMap { calendar.date(from: $0) } ?? .distantFuture
                    return leftDue < rightDue
                }
                let lines = sorted.prefix(12).map { reminder -> String in
                    var line = "- \(reminder.title ?? "(untitled)")"
                    if let due = reminder.dueDateComponents.flatMap({ calendar.date(from: $0) }) {
                        line += " — due \(formatter.string(from: due))"
                    }
                    if let list = reminder.calendar?.title {
                        line += " [\(list)]"
                    }
                    return line
                }
                continuation.resume(returning: Array(lines))
            }
        }
        if lines.isEmpty {
            return "reminders (open): none."
        }
        return "reminders (open, soonest first):\n" + lines.joined(separator: "\n")
    }

    // MARK: Contacts

    /// Name candidates: possessives ("ama's number"), words after "for"/"of",
    /// and capitalised words — at most three lookups.
    nonisolated static func contactNameCandidates(in message: String) -> [String] {
        let stopWords: Set<String> = [
            "i", "me", "my", "what", "whats", "what's", "is", "the", "a", "an", "can", "could",
            "you", "please", "clicky", "find", "get", "give", "show", "tell", "send", "call",
            "text", "email", "phone", "number", "address", "contact", "birthday", "for", "of",
            "when", "where", "who", "do", "does", "have", "and", "to", "his", "her", "their",
        ]
        let cleaned = message
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "?", with: " ")
            .replacingOccurrences(of: ",", with: " ")
            .replacingOccurrences(of: ".", with: " ")
        let words = cleaned.split(separator: " ").map(String.init)
        var candidates: [String] = []
        func add(_ raw: String) {
            let name = raw.hasSuffix("'s") ? String(raw.dropLast(2)) : raw
            let key = name.lowercased()
            guard name.count >= 2, !stopWords.contains(key),
                  !candidates.contains(where: { $0.lowercased() == key }) else { return }
            candidates.append(name)
        }
        for (index, word) in words.enumerated() {
            if word.lowercased().hasSuffix("'s") { add(word) }
            if ["for", "of"].contains(word.lowercased()), index + 1 < words.count { add(words[index + 1]) }
            if index > 0, let first = word.first, first.isUppercase { add(word) }
        }
        return Array(candidates.prefix(3))
    }

    nonisolated static func contactsSection(for message: String) async -> String? {
        await contactsSection(names: contactNameCandidates(in: message))
    }

    nonisolated static func contactsSection(names: [String]) async -> String? {
        guard !names.isEmpty else { return nil }
        let lines: [String] = await Task.detached(priority: .userInitiated) {
            let store = CNContactStore()
            let keys: [CNKeyDescriptor] = [
                CNContactGivenNameKey, CNContactFamilyNameKey, CNContactOrganizationNameKey,
                CNContactPhoneNumbersKey, CNContactEmailAddressesKey, CNContactBirthdayKey,
            ] as [CNKeyDescriptor]
            var results: [String] = []
            for name in names {
                let predicate = CNContact.predicateForContacts(matchingName: name)
                guard let contacts = try? store.unifiedContacts(matching: predicate, keysToFetch: keys) else { continue }
                for contact in contacts.prefix(3) {
                    let fullName = [contact.givenName, contact.familyName]
                        .filter { !$0.isEmpty }.joined(separator: " ")
                    var parts = [fullName.isEmpty ? contact.organizationName : fullName]
                    let phones = contact.phoneNumbers.prefix(2).map { $0.value.stringValue }
                    if !phones.isEmpty { parts.append("phone " + phones.joined(separator: ", ")) }
                    let emails = contact.emailAddresses.prefix(2).map { String($0.value) }
                    if !emails.isEmpty { parts.append("email " + emails.joined(separator: ", ")) }
                    if let birthday = contact.birthday, let month = birthday.month, let day = birthday.day {
                        parts.append("birthday \(day)/\(month)")
                    }
                    results.append("- " + parts.joined(separator: " · "))
                }
                if contacts.isEmpty { results.append("- no contact matches \"\(name)\"") }
            }
            return results
        }.value
        return lines.isEmpty ? nil : "contacts:\n" + lines.joined(separator: "\n")
    }

    // MARK: Notes

    /// A quoted phrase or the words after about/called/titled/on; nil = list
    /// the most recent notes instead.
    nonisolated static func notesQuery(in message: String) -> String? {
        if let open = message.firstIndex(where: { $0 == "\"" || $0 == "“" }) {
            let rest = message[message.index(after: open)...]
            if let close = rest.firstIndex(where: { $0 == "\"" || $0 == "”" }) {
                let quoted = rest[..<close].trimmingCharacters(in: .whitespaces)
                if !quoted.isEmpty { return quoted }
            }
        }
        let lowered = message.lowercased()
        for marker in ["note about ", "notes about ", "note called ", "note titled ", "notes on ", "note on "] {
            if let range = lowered.range(of: marker) {
                let tail = message[range.upperBound...]
                    .trimmingCharacters(in: CharacterSet(charactersIn: " ?.!"))
                let words = tail.split(separator: " ").prefix(4).joined(separator: " ")
                if !words.isEmpty { return words }
            }
        }
        return nil
    }

    nonisolated static func notesSection(for message: String) async -> String? {
        if let query = notesQuery(in: message) {
            let script = [
                "on run argv",
                "set q to item 1 of argv",
                "set out to \"\"",
                "tell application \"Notes\"",
                "set hits to (every note whose name contains q)",
                "if (count of hits) is 0 then set hits to (every note whose plaintext contains q)",
                "set c to count of hits",
                "if c > 5 then set c to 5",
                "repeat with i from 1 to c",
                "set n to item i of hits",
                "set snippet to plaintext of n",
                "if (length of snippet) > 400 then set snippet to text 1 thru 400 of snippet",
                "set out to out & name of n & (ASCII character 31) & snippet & (ASCII character 30)",
                "end repeat",
                "end tell",
                "return out",
                "end run",
            ]
            guard let output = await runAppleScript(script, arguments: [query], timeout: 10) else {
                return "notes: couldn't read Apple Notes just now."
            }
            let notes = parseRecords(output)
            if notes.isEmpty { return "notes matching \"\(query)\": none." }
            let lines = notes.map { record -> String in
                let snippet = (record.count > 1 ? record[1] : "")
                    .replacingOccurrences(of: "\n", with: " ")
                    .prefix(300)
                return "- \(record[0]): \(snippet)"
            }
            return "notes matching \"\(query)\":\n" + lines.joined(separator: "\n")
        }

        // No query: the ten most recently edited note titles.
        let script = [
            "set out to \"\"",
            "tell application \"Notes\"",
            "set allNotes to every note",
            "set c to count of allNotes",
            "if c > 200 then set c to 200",
            "repeat with i from 1 to c",
            "set n to item i of allNotes",
            "set out to out & name of n & (ASCII character 31) & ((modification date of n) as «class isot» as string) & (ASCII character 30)",
            "end repeat",
            "end tell",
            "return out",
        ]
        guard let output = await runAppleScript(script, timeout: 10) else {
            return "notes: couldn't read Apple Notes just now."
        }
        let records = parseRecords(output)
            .sorted { ($0.count > 1 ? $0[1] : "") > ($1.count > 1 ? $1[1] : "") }
            .prefix(10)
        if records.isEmpty { return "notes: no notes found." }
        return "notes (most recently edited titles):\n"
            + records.map { "- \($0[0])" }.joined(separator: "\n")
    }

    nonisolated private static func parseRecords(_ output: String) -> [[String]] {
        output
            .split(separator: "\u{1E}", omittingEmptySubsequences: true)
            .map { $0.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init) }
            .filter { !($0.first ?? "").isEmpty }
    }

    // MARK: Music

    nonisolated private static func runningPlayerName() -> String? {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        if running.contains("com.spotify.client") { return "Spotify" }
        if running.contains("com.apple.Music") { return "Music" }
        return nil
    }

    nonisolated static func nowPlayingSection() async -> String {
        guard let player = runningPlayerName() else {
            return "now playing: no music app is open."
        }
        let script = [
            "tell application \"\(player)\"",
            "set s to player state as string",
            "if s is \"stopped\" then return s",
            "return s & (ASCII character 31) & (name of current track) & (ASCII character 31) & (artist of current track) & (ASCII character 31) & (album of current track)",
            "end tell",
        ]
        guard let output = await runAppleScript(script, timeout: 6) else {
            return "now playing: \(player) didn't answer."
        }
        let fields = output.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
        guard fields.count >= 4 else { return "now playing: \(player) is \(output)." }
        return "now playing in \(player) (\(fields[0])): \"\(fields[1])\" by \(fields[2]) — album \(fields[3])."
    }

    // MARK: WRITE — instant actions

    nonisolated static func addCalendarEvent(title: String, start: Date, minutes: Int, allDay: Bool) async -> String {
        guard isConnected(.calendar) else {
            return "Calendar isn't connected yet — turn it on in Home, Settings, Connectors."
        }
        let result: String = await Task.detached(priority: .userInitiated) {
            guard let target = eventStore.defaultCalendarForNewEvents else {
                return "I couldn't find a calendar to add it to."
            }
            let event = EKEvent(eventStore: eventStore)
            event.title = title
            event.calendar = target
            event.isAllDay = allDay
            event.startDate = start
            event.endDate = allDay
                ? (Calendar.current.date(byAdding: .day, value: 1, to: start) ?? start)
                : start.addingTimeInterval(TimeInterval(max(5, minutes) * 60))
            do {
                try eventStore.save(event, span: .thisEvent, commit: true)
                let formatter = DateFormatter()
                formatter.dateFormat = allDay ? "EEEE d MMMM" : "EEEE d MMMM 'at' h:mm a"
                return "Added \(title) to your calendar for \(formatter.string(from: start))."
            } catch {
                return "Couldn't add it to your calendar: \(error.localizedDescription)"
            }
        }.value
        BrainLog.line("connectors: calendar add → \(result)")
        return result
    }

    nonisolated static func addReminder(title: String, due: Date?) async -> String {
        guard isConnected(.reminders) else {
            return "Reminders isn't connected yet — turn it on in Home, Settings, Connectors."
        }
        let result: String = await Task.detached(priority: .userInitiated) {
            guard let list = eventStore.defaultCalendarForNewReminders() else {
                return "I couldn't find a Reminders list to add it to."
            }
            let reminder = EKReminder(eventStore: eventStore)
            reminder.title = title
            reminder.calendar = list
            if let due {
                reminder.dueDateComponents = Calendar.current.dateComponents(
                    [.year, .month, .day, .hour, .minute], from: due
                )
                reminder.addAlarm(EKAlarm(absoluteDate: due))
            }
            do {
                try eventStore.save(reminder, commit: true)
                guard let due else { return "Added \(title) to Reminders." }
                let formatter = DateFormatter()
                formatter.dateFormat = "EEEE d MMMM 'at' h:mm a"
                return "Added \(title) to Reminders for \(formatter.string(from: due))."
            } catch {
                return "Couldn't add it to Reminders: \(error.localizedDescription)"
            }
        }.value
        BrainLog.line("connectors: reminders add → \(result)")
        return result
    }

    nonisolated static func addNote(title: String, body: String) async -> String {
        guard isConnected(.notes) else {
            return "Notes isn't connected yet — turn it on in Home, Settings, Connectors."
        }
        let html = "<div><b>\(escapeHTML(title))</b></div>"
            + body.split(separator: "\n", omittingEmptySubsequences: false)
                .map { "<div>\(escapeHTML(String($0)).isEmpty ? "<br>" : escapeHTML(String($0)))</div>" }
                .joined()
        let script = [
            "on run argv",
            "tell application \"Notes\" to make new note with properties {body:(item 1 of argv)}",
            "return \"ok\"",
            "end run",
        ]
        let output = await runAppleScript(script, arguments: [html], timeout: 15)
        let result = output == nil ? "Couldn't create the note in Notes." : "Created a note called \(title) in Notes."
        BrainLog.line("connectors: notes add → \(result)")
        return result
    }

    nonisolated private static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    // MARK: AppleScript (off-main, via osascript, values passed as argv)

    /// Runs a script with `osascript`; user text always travels in argv,
    /// never spliced into the source. nil on failure or timeout.
    nonisolated private static func runAppleScript(
        _ lines: [String],
        arguments: [String] = [],
        timeout: TimeInterval
    ) async -> String? {
        await Task.detached(priority: .userInitiated) { () -> String? in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = lines.flatMap { ["-e", $0] } + arguments
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return nil
            }
            let deadline = Date().addingTimeInterval(timeout)
            while process.isRunning && Date() < deadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if process.isRunning {
                process.terminate()
                return nil
            }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            guard process.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }.value
    }

    // MARK: Tag date parsing ("yyyy-MM-dd HH:mm" or "yyyy-MM-dd")

    nonisolated static func parseTagDate(_ text: String) -> (date: Date, allDay: Bool)? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        for format in ["yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd H:mm"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return (date, false) }
        }
        formatter.dateFormat = "yyyy-MM-dd"
        if let date = formatter.date(from: trimmed) { return (date, true) }
        return nil
    }
}
