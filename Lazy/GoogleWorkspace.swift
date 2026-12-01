//
//  GoogleWorkspace.swift
//  Clicky
//
//  C11 — Google Calendar + Google Drive connectors. One Google sign-in
//  (`OAuthGrant.googleWorkspace`) that REUSES the Gmail OAuth client in
//  mail-clients.json — no new credential — but keeps its own token in the
//  Keychain (`google:tokens`), so connecting or disconnecting it never
//  touches mail.
//
//  Scopes: calendar.events (read + add events on the primary calendar),
//  drive.readonly (search files, read Google Docs/Sheets/Slides text),
//  openid + email (which account is connected).
//
//  One-time setup in the Google Cloud project that owns the Gmail client:
//  enable "Google Calendar API" and "Google Drive API" (APIs & Services →
//  Library). Until then Google answers 403 "accessNotConfigured" — the
//  error text is surfaced verbatim so the cause is obvious.
//
//  Same shape as LocalConnectors: a context block on the chat path that
//  costs nothing unless the message asks about the calendar or Drive, and
//  an instant [TASK:gcal …] action. All network — every request has an 8 s
//  timeout so a slow Google can't stall a turn.
//

import AppKit
import Combine
import Foundation

@MainActor
final class GoogleWorkspaceManager: ObservableObject {
    @Published private(set) var isConnected: Bool
    @Published private(set) var email: String?
    @Published private(set) var isConnecting = false
    @Published private(set) var lastMessage: String?

    init() {
        isConnected = UserDefaults.standard.bool(forKey: GoogleWorkspace.connectedDefaultsKey)
        email = UserDefaults.standard.string(forKey: GoogleWorkspace.emailDefaultsKey)
    }

    /// Launch: trust the Keychain, not the flag (tokens may have been wiped).
    func restore() async {
        let hasTokens = await MailOAuthService.storedTokens(grant: .googleWorkspace) != nil
        if hasTokens != isConnected {
            setConnected(hasTokens, email: hasTokens ? email : nil)
        }
    }

    func connect() async {
        guard !isConnecting else { return }
        isConnecting = true
        defer { isConnecting = false }
        lastMessage = "Finish signing in in your browser…"
        guard await MailOAuthService.connect(grant: .googleWorkspace) != nil else {
            lastMessage = "Sign-in didn't finish — try Connect again."
            return
        }
        let accountEmail = await GoogleWorkspace.fetchAccountEmail()
        setConnected(true, email: accountEmail)
        lastMessage = "Google connected\(accountEmail.map { " as \($0)" } ?? "")."
        BrainLog.line("google: connected\(accountEmail == nil ? "" : " (account email known)")")
    }

    func disconnect() async {
        await MailOAuthService.revoke(grant: .googleWorkspace)
        MailOAuthService.deleteTokens(grant: .googleWorkspace)
        setConnected(false, email: nil)
        lastMessage = "Google disconnected."
        BrainLog.line("google: disconnected")
    }

    private func setConnected(_ connected: Bool, email newEmail: String?) {
        isConnected = connected
        email = newEmail
        UserDefaults.standard.set(connected, forKey: GoogleWorkspace.connectedDefaultsKey)
        if let newEmail {
            UserDefaults.standard.set(newEmail, forKey: GoogleWorkspace.emailDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: GoogleWorkspace.emailDefaultsKey)
        }
    }
}

enum GoogleWorkspace {
    nonisolated static let connectedDefaultsKey = "clickyGoogleWorkspaceConnected"
    nonisolated static let emailDefaultsKey = "clickyGoogleWorkspaceEmail"

    static var isConnected: Bool {
        UserDefaults.standard.bool(forKey: connectedDefaultsKey)
    }

    // MARK: HTTP

    private struct Response {
        let status: Int
        let data: Data
        var json: [String: Any]? { try? JSONSerialization.jsonObject(with: data) as? [String: Any] }
        var ok: Bool { (200..<300).contains(status) }

        /// Google's own error message ("Google Calendar API has not been
        /// used in project … or it is disabled"), trimmed for speech/chat.
        var errorText: String {
            if let error = json?["error"] as? [String: Any], let message = error["message"] as? String {
                return String(message.prefix(220))
            }
            return "Google replied \(status)"
        }
    }

    private static func request(
        _ urlString: String,
        method: String = "GET",
        body: [String: Any]? = nil
    ) async -> Response? {
        guard let url = URL(string: urlString),
              let tokens = await MailOAuthService.validTokens(grant: .googleWorkspace) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = method
        request.setValue("Bearer \(tokens.accessToken)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let result = Response(status: status, data: data)
            if !result.ok {
                BrainLog.line("google: \(method) \(url.path) → \(status) \(result.errorText)")
            }
            return result
        } catch {
            BrainLog.line("google: \(method) \(url.path) failed — \(error.localizedDescription)")
            return nil
        }
    }

    private static func encoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? value
    }

    static func fetchAccountEmail() async -> String? {
        guard let response = await request("https://openidconnect.googleapis.com/v1/userinfo"),
              response.ok else { return nil }
        return response.json?["email"] as? String
    }

    // MARK: Calendar

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func calendarSection(for lowered: String) async -> String {
        let (start, end, label) = LocalConnectors.calendarRange(for: lowered)
        let url = "https://www.googleapis.com/calendar/v3/calendars/primary/events"
            + "?singleEvents=true&orderBy=startTime&maxResults=15"
            + "&timeMin=\(encoded(isoFormatter.string(from: start)))"
            + "&timeMax=\(encoded(isoFormatter.string(from: end)))"
        guard let response = await request(url) else {
            return "google calendar: couldn't reach Google just now."
        }
        guard response.ok else {
            return "google calendar: unavailable — \(response.errorText)"
        }
        let items = (response.json?["items"] as? [[String: Any]]) ?? []
        if items.isEmpty { return "google calendar (\(label)): nothing scheduled." }

        let day = DateFormatter()
        day.dateFormat = "EEE d MMM"
        let time = DateFormatter()
        time.dateFormat = "h:mm a"
        let lines = items.map { item -> String in
            let title = (item["summary"] as? String) ?? "(untitled)"
            let startInfo = item["start"] as? [String: Any] ?? [:]
            let endInfo = item["end"] as? [String: Any] ?? [:]
            var when = "?"
            if let dateTime = (startInfo["dateTime"] as? String).flatMap(isoFormatter.date(from:)) {
                when = "\(day.string(from: dateTime)) \(time.string(from: dateTime))"
                if let endTime = (endInfo["dateTime"] as? String).flatMap(isoFormatter.date(from:)) {
                    when += "–\(time.string(from: endTime))"
                }
            } else if let date = (startInfo["date"] as? String).flatMap(dayFormatter.date(from:)) {
                when = "\(day.string(from: date)), all day"
            }
            var line = "- \(when): \(title)"
            if let location = item["location"] as? String, !location.isEmpty {
                line += " @ \(location.prefix(60))"
            }
            return line
        }
        return "google calendar (\(label)):\n" + lines.joined(separator: "\n")
    }

    static func addCalendarEvent(title: String, start: Date, minutes: Int, allDay: Bool) async -> String {
        guard isConnected else {
            return "Google Calendar isn't connected yet — connect Google in Home, Settings, Connectors."
        }
        let zone = TimeZone.current.identifier
        let body: [String: Any]
        if allDay {
            let next = Calendar.current.date(byAdding: .day, value: 1, to: start) ?? start
            body = [
                "summary": title,
                "start": ["date": dayFormatter.string(from: start)],
                "end": ["date": dayFormatter.string(from: next)],
            ]
        } else {
            let end = start.addingTimeInterval(TimeInterval(max(5, minutes) * 60))
            body = [
                "summary": title,
                "start": ["dateTime": isoFormatter.string(from: start), "timeZone": zone],
                "end": ["dateTime": isoFormatter.string(from: end), "timeZone": zone],
            ]
        }
        guard let response = await request(
            "https://www.googleapis.com/calendar/v3/calendars/primary/events",
            method: "POST",
            body: body
        ) else {
            return "Couldn't reach Google Calendar — check the connection and try again."
        }
        guard response.ok else {
            return "Google Calendar didn't take it: \(response.errorText)"
        }
        let formatter = DateFormatter()
        formatter.dateFormat = allDay ? "EEEE d MMMM" : "EEEE d MMMM 'at' h:mm a"
        BrainLog.line("google: calendar event added")
        return "Added \(title) to your Google Calendar for \(formatter.string(from: start))."
    }

    // MARK: Drive

    nonisolated static let driveCues = [
        "google drive", "my drive", "in drive", "on drive", "drive file", "from drive",
        "google doc", "google sheet", "google slide", "spreadsheet", "my docs",
        "doc called", "doc about", "doc named", "document called", "document about", "document named",
        "sheet called", "presentation called", "slides about",
    ]

    /// A quoted phrase or the words after about/called/named/titled; nil =
    /// list the most recently edited files.
    nonisolated static func driveQuery(in message: String) -> String? {
        if let open = message.firstIndex(where: { $0 == "\"" || $0 == "“" }) {
            let rest = message[message.index(after: open)...]
            if let close = rest.firstIndex(where: { $0 == "\"" || $0 == "”" }) {
                let quoted = rest[..<close].trimmingCharacters(in: .whitespaces)
                if !quoted.isEmpty { return quoted }
            }
        }
        let lowered = message.lowercased()
        for marker in [" about ", " called ", " named ", " titled ", " on "] {
            if let range = lowered.range(of: marker) {
                let tail = message[range.upperBound...]
                    .trimmingCharacters(in: CharacterSet(charactersIn: " ?.!"))
                let stop: Set<String> = ["in", "on", "from", "my", "google", "drive", "please"]
                let words = tail.split(separator: " ")
                    .prefix { !stop.contains($0.lowercased()) }
                    .prefix(4)
                    .joined(separator: " ")
                if !words.isEmpty { return words }
            }
        }
        return nil
    }

    static func driveSection(for message: String) async -> String {
        let fields = encoded("files(id,name,mimeType,modifiedTime,webViewLink)")
        let url: String
        let heading: String
        if let query = driveQuery(in: message) {
            let escaped = query.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "\\'")
            let q = "trashed = false and (name contains '\(escaped)' or fullText contains '\(escaped)')"
            url = "https://www.googleapis.com/drive/v3/files?pageSize=8&fields=\(fields)&q=\(encoded(q))"
            heading = "google drive files matching \"\(query)\""
        } else {
            url = "https://www.googleapis.com/drive/v3/files?pageSize=10&fields=\(fields)"
                + "&orderBy=\(encoded("modifiedTime desc"))&q=\(encoded("trashed = false"))"
            heading = "google drive (most recently edited)"
        }
        guard let response = await request(url) else {
            return "google drive: couldn't reach Google just now."
        }
        guard response.ok else {
            return "google drive: unavailable — \(response.errorText)"
        }
        let files = (response.json?["files"] as? [[String: Any]]) ?? []
        if files.isEmpty { return "\(heading): none." }

        let lines = files.map { file -> String in
            let name = (file["name"] as? String) ?? "(untitled)"
            let kind = kindName(file["mimeType"] as? String ?? "")
            let modified = (file["modifiedTime"] as? String).map { String($0.prefix(10)) } ?? ""
            var line = "- \(name) (\(kind)\(modified.isEmpty ? "" : ", edited \(modified)"))"
            if let link = file["webViewLink"] as? String { line += " \(link)" }
            return line
        }
        var section = "\(heading):\n" + lines.joined(separator: "\n")

        // The top Google Doc/Sheet/Slides hit's opening text, so "what does
        // my doc about X say?" can be answered without opening it.
        if let top = files.first, let id = top["id"] as? String,
           let exportType = exportMimeType(for: top["mimeType"] as? String ?? ""),
           let excerpt = await exportText(fileID: id, mimeType: exportType) {
            section += "\n\nopening text of \"\((top["name"] as? String) ?? "the top file")\":\n\(excerpt)"
        }
        return section
    }

    private static func kindName(_ mimeType: String) -> String {
        switch mimeType {
        case "application/vnd.google-apps.document": return "Google Doc"
        case "application/vnd.google-apps.spreadsheet": return "Google Sheet"
        case "application/vnd.google-apps.presentation": return "Google Slides"
        case "application/vnd.google-apps.folder": return "folder"
        case "application/pdf": return "PDF"
        default:
            return mimeType.split(separator: "/").last.map(String.init) ?? "file"
        }
    }

    private static func exportMimeType(for mimeType: String) -> String? {
        switch mimeType {
        case "application/vnd.google-apps.document", "application/vnd.google-apps.presentation":
            return "text/plain"
        case "application/vnd.google-apps.spreadsheet":
            return "text/csv"
        default:
            return nil
        }
    }

    private static func exportText(fileID: String, mimeType: String) async -> String? {
        let url = "https://www.googleapis.com/drive/v3/files/\(encoded(fileID))/export?mimeType=\(encoded(mimeType))"
        guard let response = await request(url), response.ok,
              let text = String(data: response.data.prefix(6_000), encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(900))
    }

    // MARK: Chat context

    /// Google Calendar / Drive context for one message, or nil (zero bytes)
    /// when the message asks about neither.
    static func contextBlock(for message: String) async -> String? {
        let lowered = message.lowercased()
        let wantsCalendar = LocalConnectors.mentions(LocalConnectors.calendarCues, in: lowered)
        let wantsDrive = LocalConnectors.mentions(driveCues, in: lowered)
        guard wantsCalendar || wantsDrive else { return nil }

        guard isConnected else {
            // Calendar's "not connected" line already comes from the local
            // connector; only Drive needs its own.
            guard wantsDrive else { return nil }
            return "google drive is not connected yet — if the answer needs it, tell the user to connect Google in Home → Settings → Connectors (don't guess file contents)."
        }

        var sections: [String] = []
        if wantsCalendar { sections.append(await calendarSection(for: lowered)) }
        if wantsDrive { sections.append(await driveSection(for: message)) }
        let block = "connected Google account (live data, read just now — trust it over memory):\n"
            + sections.joined(separator: "\n\n")
        BrainLog.line("google: context \(block.utf8.count) bytes (\(sections.count) section(s))")
        return block
    }
}

private extension CharacterSet {
    /// Query-value safe: unreserved characters only (`&`, `=`, `+`, `'` …
    /// get escaped), so Drive's `q` and ISO dates survive intact.
    static let urlQueryValueAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()
}
