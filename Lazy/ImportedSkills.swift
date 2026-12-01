//
//  ImportedSkills.swift
//  Clicky
//
//  M12 — the skills ecosystem: install Agent Skills from any public GitHub
//  repo, the agentskills.io standard OpenJarvis adopts — a directory holding
//  a `SKILL.md` with YAML frontmatter (name / description / license /
//  compatibility / metadata) plus optional `scripts/`, `references/` and
//  `assets/`.
//
//  Three decisions taken at plan time, recorded here because each one shapes
//  the code below:
//    1. NATIVE SWIFT PORT — no Python, no uv, no `jarvis` binary. The app
//       stays one .app with no runtime dependency, which keeps rule 1
//       (typecheck only, never xcodebuild) and the single-DMG story intact.
//    2. KEYLESS (hard rule 2) — api.github.com and raw.githubusercontent.com
//       both answer without a token for the two calls an install needs, so
//       the credential count stays exactly two and the price stays $0.
//    3. CURATED, NOT MIRROR-ALL — OpenClaw lists ~13,700 skills, and every
//       installed skill's one-liner rides in the system prompt of EVERY
//       turn. The catalog therefore has a hard cap and a repo scan reads at
//       most 300 SKILL.md paths; asking for more is REFUSED with a number
//       instead of silently swallowed, because a silent cap that swallows
//       work is exactly how a feature starts lying to the user.
//
//  The 38 bundled MIT skills are untouched — they keep their own store, their
//  own install path and their always-on catalog block. Imported skills are
//  ADDED after them, and a name collision loses to the bundled one, so
//  built-in behavior can never change under the user's feet.
//

import Foundation

enum ImportedSkills {

    // MARK: - Record

    /// One installed skill. `summary` is the frontmatter `description` —
    /// named `summary` so it never collides with
    /// `CustomStringConvertible.description` in JSON keys or log lines.
    struct Record: Identifiable, Codable, Equatable {
        let id: UUID
        var name: String
        var summary: String
        var body: String
        var license: String?
        /// `owner/repo` — enough to re-sync a single skill later.
        var source: String
        var sourcePath: String
        var branch: String
        var importedAt: Date
        var updatedAt: Date

        /// The catalog/injection shape the existing skill engine already
        /// speaks, so bundled and imported skills share one matcher.
        var entry: BundledSkills.Entry {
            BundledSkills.Entry(name: name, description: summary, body: body)
        }
    }

    /// What a scan found in a repository, held on screen until the user
    /// confirms the install (scan and fetch are separate round trips on
    /// purpose: fetching every body before showing anything would cost 60
    /// raw downloads for a list the user may not want).
    struct RepositoryScan: Equatable {
        let owner: String
        let repo: String
        let branch: String
        let repositoryLicense: String?
        let skillPaths: [String]
        let wasTruncated: Bool

        var sourceLabel: String { "\(owner)/\(repo)" }
    }

    /// Result of one install pass, so the UI can say what actually happened
    /// instead of "done".
    struct InstallOutcome: Equatable {
        var newCount = 0
        var updatedCount = 0
        var bundledCollisions = 0
        var rejectedCount = 0
    }

    struct Failure: Error {
        let message: String
    }

    // MARK: - Caps

    /// Installed skills that may exist (and therefore advertise) at once.
    /// 60 keeps the always-on catalog block bounded: every one of these
    /// lines is paid on EVERY turn, so this number IS the latency budget.
    static let maximumSkillCount = 60
    /// Per-skill body cap — same order as BundledSkills' injection cap, and
    /// it bounds the on-disk JSON no matter what a repo ships.
    static let maximumBodyUTF8Bytes = 32_768
    /// A scan reads at most this many SKILL.md paths (the curated ceiling).
    static let maximumScannedSkillPathCount = 300
    /// Catalog one-liner cap, so one wordy upstream description cannot
    /// double the prompt block.
    static let maximumSummaryCharacterCount = 90
    /// Raw fetches in flight at once during an install.
    private static let fetchBatchSize = 8
    private static let requestTimeout: TimeInterval = 20

    // MARK: - Storage

    private static var storageURL: URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("com.yourcompany.leanring-buddy", isDirectory: true)
            .appendingPathComponent("imported-skills.json")
    }

    private static var cachedRecords: [Record]?

    /// Reads the store once per launch (mirrors the `userSkills` pattern in
    /// CompanionManager: a corrupt or missing file is empty, never a crash).
    static func loadFromDisk() -> [Record] {
        if let cachedRecords { return cachedRecords }
        guard let url = storageURL, let data = try? Data(contentsOf: url) else {
            cachedRecords = []
            return []
        }
        let decoded = (try? JSONDecoder().decode([Record].self, from: data)) ?? []
        cachedRecords = decoded
        return decoded
    }

    static func save(_ records: [Record]) {
        cachedRecords = records
        guard let url = storageURL, let data = try? JSONEncoder().encode(records) else { return }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            BrainLog.line("skills: could not write \(url.lastPathComponent) — \(error.localizedDescription)")
        }
    }

    // MARK: - SKILL.md frontmatter (agentskills.io)

    /// Splits the `---` YAML fence from the body of a SKILL.md. Pragmatic by
    /// design — flat `key: value` pairs, quoted values, folded (`>`) and
    /// literal (`|`) scalars, and indented continuations. Nested maps (the
    /// optional `metadata:` block) collapse into one line, which is fine:
    /// only name/description/license drive anything here.
    static func parseSkillFile(_ text: String) -> (fields: [String: String], body: String)? {
        let lines = text.components(separatedBy: "\n")
        var index = 0
        while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
            index += 1
        }
        guard index < lines.count, lines[index].trimmingCharacters(in: .whitespaces) == "---" else {
            return nil
        }
        index += 1

        var fields: [String: String] = [:]
        var key = ""
        var value = ""
        var openBlockScalar: Character?
        var blockScalarIndent = 0
        var bodyStart: Int?

        func commit() {
            let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty, !trimmedValue.isEmpty { fields[key] = trimmedValue }
            key = ""
            value = ""
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed == "---" || trimmed == "..." {
                commit()
                bodyStart = index + 1
                break
            }

            let indent = line.prefix { $0 == " " || $0 == "\t" }.count

            if let blockScalar = openBlockScalar {
                // A non-empty line no deeper than the opening key closes the
                // scalar and is re-read as an ordinary field next pass.
                if !trimmed.isEmpty, indent <= blockScalarIndent {
                    openBlockScalar = nil
                    continue
                }
                if trimmed.isEmpty {
                    value += "\n"
                } else if blockScalar == ">" {
                    value += (value.isEmpty ? "" : " ") + trimmed
                } else {
                    value += "\n" + trimmed
                }
                index += 1
                continue
            }

            if trimmed.isEmpty {
                index += 1
                continue
            }

            if indent > 0, !key.isEmpty {
                // Continuation or nested map — folded onto the current key.
                value += " " + trimmed
                index += 1
                continue
            }

            guard indent == 0, let colon = trimmed.firstIndex(of: ":") else {
                index += 1
                continue
            }

            let rawKey = String(trimmed[trimmed.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
            let rawValue = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)

            commit()
            key = rawKey.lowercased()

            if rawValue == "|" || rawValue == "|-" || rawValue == ">" || rawValue == ">-" {
                openBlockScalar = rawValue.first
                blockScalarIndent = indent
                index += 1
                continue
            }

            value = unquoted(rawValue)
            index += 1
        }

        commit()
        guard !fields.isEmpty else { return nil }
        let body = bodyStart.map { lines[$0...].joined(separator: "\n") } ?? ""
        return (fields, body)
    }

    private static func unquoted(_ rawValue: String) -> String {
        guard rawValue.count >= 2 else { return rawValue }
        let first = rawValue.first
        let last = rawValue.last
        if (first == "\"" && last == "\"") || (first == "'" && last == "'") {
            return String(rawValue.dropFirst().dropLast())
        }
        return rawValue
    }

    // MARK: - Name validation (agentskills.io `name` field)

    private static let skillNamePattern = try? NSRegularExpression(
        pattern: "^[a-z0-9]+(?:-[a-z0-9]+)*$"
    )

    /// 1–64 chars, lowercase alphanumerics and SINGLE hyphens, never leading
    /// or trailing. The `--` case is what separates `pdf-processing` from
    /// `pdf--processing`, which the spec calls invalid.
    static func isWellFormedSkillName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 64, let pattern = skillNamePattern else { return false }
        return pattern.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
    }

    // MARK: - GitHub source

    /// Accepts `owner/repo`, a full GitHub URL, or a URL ending in
    /// `/tree/<branch>`. Anything that isn't GitHub (GitLab, a bare domain,
    /// a single word) returns nil rather than being guessed at.
    static func repositoryReference(from raw: String) -> (owner: String, repo: String, branch: String?)? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        if text.hasSuffix(".git") { text = String(text.dropLast(4)) }
        guard !text.isEmpty else { return nil }

        let parts: [String]
        if let marker = text.range(of: "github.com/") {
            parts = String(text[marker.upperBound...]).split(separator: "/").map(String.init)
        } else {
            parts = text.split(separator: "/").map(String.init)
        }
        guard parts.count >= 2 else { return nil }

        let owner = parts[0]
        let repo = parts[1]
        // Validated HERE rather than at the call site: both strings are
        // interpolated straight into a URL, and `URL(string:)!` turns a
        // stray space or a unicode look-alike into a crash instead of an
        // error message. This also absorbs the `https:`/`gitlab.com` shape
        // a non-GitHub URL produces, so those get the same honest refusal.
        guard isSafeGitHubComponent(owner), isSafeGitHubComponent(repo) else { return nil }

        var branch: String?
        if parts.count >= 4, parts[2] == "tree" {
            let branchName = parts[3]
            guard isSafeGitHubComponent(branchName) else { return nil }
            branch = branchName
        }
        return (owner, repo, branch)
    }

    /// GitHub's owner/repo/branch components are ASCII letters, digits,
    /// `-`, `_` and `.` (a dot is legal in a repo name). Anything else is
    /// refused before it can reach a URL.
    private static func isSafeGitHubComponent(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.utf8.allSatisfy { byte in
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x5F, 0x2E:
                return true
            default:
                return false
            }
        }
    }

    /// Two keyless API calls: the repo (default branch + license) and the
    /// recursive tree, filtered to files literally named `SKILL.md`.
    static func indexRepository(owner: String, repo: String, branch preferredBranch: String?) async throws -> RepositoryScan {
        guard isSafeGitHubComponent(owner), isSafeGitHubComponent(repo) else {
            throw Failure(message: "Use owner/repo or a github.com URL — letters, digits, '-', '_' and '.' only, no spaces.")
        }

        guard let repoURL = URL(string: "https://api.github.com/repos/\(owner)/\(repo)") else {
            throw Failure(message: "That isn't a GitHub owner/repo — check the spelling.")
        }
        var request = URLRequest(url: repoURL)
        request.setValue("Lazy-Clicky/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = requestTimeout

        let repoPayload: [String: Any]
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw Failure(message: "GitHub did not answer for \(owner)/\(repo).")
            }
            guard http.statusCode == 200 else {
                throw Failure(message: githubRefusalMessage(statusCode: http.statusCode, source: "\(owner)/\(repo)"))
            }
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Failure(message: "Couldn't read GitHub's response for \(owner)/\(repo).")
            }
            repoPayload = parsed
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure(message: "Couldn't reach GitHub — \(error.localizedDescription)")
        }

        let branch = preferredBranch
            ?? (repoPayload["default_branch"] as? String)
            ?? "main"
        let repositoryLicense = (repoPayload["license"] as? [String: Any])?["spdx_id"] as? String

        // The branch rides in a URL path too, so it gets the same test —
        // a hostile `default_branch` must not become a malformed request.
        guard isSafeGitHubComponent(branch) else {
            throw Failure(message: "\(owner)/\(repo) reports an unusable branch name.")
        }

        guard let treeURL = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/git/trees/\(branch)?recursive=1") else {
            throw Failure(message: "That isn't a GitHub owner/repo — check the spelling.")
        }
        var treeRequest = URLRequest(url: treeURL)
        treeRequest.setValue("Lazy-Clicky/1.0", forHTTPHeaderField: "User-Agent")
        treeRequest.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        treeRequest.timeoutInterval = requestTimeout

        let treePayload: [String: Any]
        do {
            let (data, response) = try await URLSession.shared.data(for: treeRequest)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                throw Failure(message: githubRefusalMessage(statusCode: status, source: "\(owner)/\(repo)"))
            }
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Failure(message: "Couldn't read the file tree for \(owner)/\(repo).")
            }
            treePayload = parsed
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure(message: "Couldn't reach GitHub — \(error.localizedDescription)")
        }

        let tree = treePayload["tree"] as? [[String: Any]] ?? []
        var skillPaths: [String] = []
        for item in tree {
            guard item["type"] as? String == "blob", let path = item["path"] as? String else { continue }
            let fileName = path.split(separator: "/").last.map(String.init) ?? ""
            guard fileName.lowercased() == "skill.md" else { continue }
            skillPaths.append(path)
            if skillPaths.count >= maximumScannedSkillPathCount { break }
        }
        skillPaths.sort()

        if skillPaths.isEmpty {
            throw Failure(message: "\(owner)/\(repo) has no SKILL.md files — nothing to install.")
        }

        return RepositoryScan(
            owner: owner,
            repo: repo,
            branch: branch,
            repositoryLicense: repositoryLicense == "NOASSERTION" ? nil : repositoryLicense,
            skillPaths: skillPaths,
            wasTruncated: (treePayload["truncated"] as? Bool ?? false) || skillPaths.count >= maximumScannedSkillPathCount
        )
    }

    /// Refusals named honestly. 403/429 is the one that matters: this app
    /// is deliberately keyless, so it shares the anonymous 60-requests-per-
    /// hour bucket, and "GitHub replied 403" would send the user hunting
    /// for a bug that is only a rate limit.
    private static func githubRefusalMessage(statusCode: Int, source: String) -> String {
        switch statusCode {
        case 404:
            return "No public repository at \(source)."
        case 403, 429:
            return "GitHub is rate-limiting this Mac right now (the keyless limit is 60 requests/hour) — try again in a few minutes."
        case 451:
            return "\(source) is unavailable for legal reasons."
        case 401:
            return "GitHub asked for credentials on \(source) — it may be private or deprecated."
        default:
            return "GitHub replied \(statusCode) for \(source)."
        }
    }

    /// One raw download. Deliberately MainActor-isolated (the default): the
    /// only blocking work is the `await`, and a suspended await RELEASES the
    /// actor — so the eight children in a batch still overlap on the wire
    /// while none of them ever touches isolated state from a background
    /// task. Marking it `nonisolated` instead would have made it read
    /// `requestTimeout` across isolation for no gain.
    static func fetchSkillBody(owner: String, repo: String, branch: String, path: String) async -> String? {
        let encodedPath = path.split(separator: "/").map(String.init)
            .joined(separator: "/")
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        guard let url = URL(string: "https://raw.githubusercontent.com/\(owner)/\(repo)/\(branch)/\(encodedPath)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.setValue("Lazy-Clicky/1.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = requestTimeout
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200 else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Fetches in small batches rather than one unbounded fan-out — 300
    /// simultaneous connections to a CDN is how a well-mannered installer
    /// gets itself rate-limited mid-install.
    static func fetchSkillBodies(owner: String, repo: String, branch: String, paths: [String]) async -> [String: String] {
        var collected: [String: String] = [:]
        var startIndex = paths.startIndex
        while startIndex < paths.endIndex {
            let nextIndex = paths.index(startIndex, offsetBy: fetchBatchSize, limitedBy: paths.endIndex)
                ?? paths.endIndex
            let batchPaths = Array(paths[startIndex..<nextIndex])
            let batch = await withTaskGroup(of: (String, String?).self) { group -> [String: String] in
                for path in batchPaths {
                    group.addTask {
                        let body = await fetchSkillBody(owner: owner, repo: repo, branch: branch, path: path)
                        return (path, body)
                    }
                }
                var results: [String: String] = [:]
                for await (path, body) in group {
                    if let body { results[path] = body }
                }
                return results
            }
            collected.merge(batch) { _, fresh in fresh }
            startIndex = nextIndex
        }
        return collected
    }

    // MARK: - On-disk mirror

    /// `skills/imported/<name>.md` — same Finder-browsable affordance the
    /// bundled skills get, in its own subdirectory so an imported name can
    /// never shadow a bundled file. Regenerated on install and on re-sync;
    /// the JSON is the source of truth.
    private static func mirrorDirectory() -> URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("com.yourcompany.leanring-buddy", isDirectory: true)
            .appendingPathComponent("skills", isDirectory: true)
            .appendingPathComponent("imported", isDirectory: true)
    }

    static func writeMirrorFile(for record: Record) {
        guard let directory = mirrorDirectory() else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var frontmatter = "---\nname: \(record.name)\ndescription: \(record.summary)\n"
            if let license = record.license, !license.isEmpty {
                frontmatter += "license: \(license)\n"
            }
            frontmatter += "source: \(record.source)\n---\n"
            let contents = frontmatter + record.body
            try contents.write(to: directory.appendingPathComponent("\(record.name).md"), atomically: true, encoding: .utf8)
        } catch {
            BrainLog.line("skills: could not mirror \(record.name) — \(error.localizedDescription)")
        }
    }

    static func removeMirrorFile(named name: String) {
        guard let directory = mirrorDirectory() else { return }
        let url = directory.appendingPathComponent("\(name).md")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Catalog helpers

    /// One-liner trimmed to the catalog cap, so a single upstream essay
    /// can't own the system prompt.
    static func catalogSummary(for summary: String) -> String {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maximumSummaryCharacterCount else { return trimmed }
        return String(trimmed.prefix(maximumSummaryCharacterCount)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Byte size of a catalog block — surfaced in the bench so prompt cost
    /// is a number the user can see instead of a latency they can feel.
    static func utf8Length(of text: String) -> Int { text.utf8.count }

    /// Crude but honest token estimate (≈4 bytes/token for English +
    /// markdown), used only for display.
    static func estimatedTokens(forUTF8Bytes byteCount: Int) -> Int { byteCount / 4 }
}

// MARK: - CompanionManager integration

extension CompanionManager {

    /// Every skill the brain can see: the 38 bundled MIT skills first, then
    /// the ones installed from GitHub. Bundled first so a name collision
    /// keeps the built-in body.
    var skillCatalogEntries: [BundledSkills.Entry] {
        BundledSkills.all + importedSkills.map(\.entry)
    }

    /// The always-on catalog block appended to the system prompt. With
    /// nothing installed this returns `BundledSkills.catalogBlock()`
    /// byte-for-byte — an empty extension must not cost one token, because
    /// the M9 latency rule is measured on turns where nothing changed.
    var skillCatalogBlock: String {
        let bundledBlock = BundledSkills.catalogBlock()
        guard !importedSkills.isEmpty else { return bundledBlock }

        let installedLines = importedSkills
            .map { "- \($0.name): \(ImportedSkills.catalogSummary(for: $0.summary))" }
            .joined(separator: "\n")
        return bundledBlock + "\n\n" + """
        installed skills catalog (imported from GitHub by you; each keeps the license \
        from its own frontmatter — see NOTICE.md):
        \(installedLines)
        """
    }

    /// Local, free match across BOTH catalogs. No brain call, no network.
    func matchedSkillEntries(forMessage message: String) -> [BundledSkills.Entry] {
        BundledSkills.matchingEntries(in: skillCatalogEntries, forMessage: message)
    }

    /// M12 — scan a repository: two keyless API calls, then the skill list
    /// is shown and NOTHING is written until the user confirms the install.
    func scanSkillRepository(_ rawSource: String) async throws -> ImportedSkills.RepositoryScan {
        guard let reference = ImportedSkills.repositoryReference(from: rawSource) else {
            throw ImportedSkills.Failure(
                message: "Use owner/repo or a github.com URL — letters, digits, '-', '_' and '.' only, no spaces."
            )
        }
        return try await ImportedSkills.indexRepository(
            owner: reference.owner,
            repo: reference.repo,
            branch: reference.branch
        )
    }

    /// M12 — fetch the bodies the scan listed, validate each against the
    /// agentskills.io rules, and merge into the store.
    @discardableResult
    func installScannedSkills(_ scan: ImportedSkills.RepositoryScan) async -> ImportedSkills.InstallOutcome {
        let cappedPaths = Array(scan.skillPaths.prefix(ImportedSkills.maximumSkillCount))
        let bodies = await ImportedSkills.fetchSkillBodies(
            owner: scan.owner,
            repo: scan.repo,
            branch: scan.branch,
            paths: cappedPaths
        )

        let bundledNames = Set(BundledSkills.all.map(\.name))
        let sourceLabel = scan.sourceLabel
        var records = importedSkills
        var outcome = ImportedSkills.InstallOutcome()
        let now = Date()

        for path in cappedPaths {
            guard let rawSkillFile = bodies[path],
                  let parsed = ImportedSkills.parseSkillFile(rawSkillFile) else {
                outcome.rejectedCount += 1
                continue
            }

            // The spec wants `name` to match the parent directory; repos in
            // the wild get this wrong constantly, so the directory is the
            // fallback rather than a rejection.
            var name = (parsed.fields["name"] ?? "").lowercased()
            if !ImportedSkills.isWellFormedSkillName(name) {
                let parentDirectory = path.split(separator: "/").dropLast().last.map(String.init) ?? ""
                name = parentDirectory.lowercased()
            }
            guard ImportedSkills.isWellFormedSkillName(name) else {
                outcome.rejectedCount += 1
                continue
            }
            guard !bundledNames.contains(name) else {
                // Bundled wins — built-in behavior never changes under the
                // user's feet, and saying so beats silently dropping it.
                outcome.bundledCollisions += 1
                continue
            }

            var body = parsed.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if body.utf8.count > ImportedSkills.maximumBodyUTF8Bytes {
                let truncated = Data(body.utf8.prefix(ImportedSkills.maximumBodyUTF8Bytes))
                body = String(decoding: truncated, as: UTF8.self)
                    + "\n…(skill body truncated at \(ImportedSkills.maximumBodyUTF8Bytes / 1024)KB)"
            }
            guard !body.isEmpty else {
                outcome.rejectedCount += 1
                continue
            }

            var summary = (parsed.fields["description"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if summary.isEmpty {
                summary = "Imported from \(sourceLabel)."
            }
            let license = parsed.fields["license"] ?? scan.repositoryLicense

            var record = ImportedSkills.Record(
                id: UUID(),
                name: name,
                summary: summary,
                body: body,
                license: license,
                source: sourceLabel,
                sourcePath: path,
                branch: scan.branch,
                importedAt: now,
                updatedAt: now
            )

            if let existingIndex = records.firstIndex(where: { $0.name == name }) {
                // Same skill re-fetched: keep the identity and the original
                // import date, so the overflow rule below can never evict a
                // skill merely because it was re-synced.
                var existing = records[existingIndex]
                existing.summary = summary
                existing.body = body
                existing.license = license
                existing.sourcePath = path
                existing.branch = scan.branch
                existing.updatedAt = now
                records[existingIndex] = existing
                record = existing
                outcome.updatedCount += 1
            } else {
                records.append(record)
                outcome.newCount += 1
            }
            ImportedSkills.writeMirrorFile(for: record)
        }

        // Re-sync of an existing source replaces in place, so only genuinely
        // NEW skills can push the store over its ceiling.
        if records.count > ImportedSkills.maximumSkillCount {
            let overflow = records.count - ImportedSkills.maximumSkillCount
            let removable = Array(
                records
                    .filter { !bundledNames.contains($0.name) }
                    .sorted { $0.importedAt < $1.importedAt }
                    .prefix(overflow)
            )
            for record in removable {
                records.removeAll { $0.id == record.id }
                ImportedSkills.removeMirrorFile(named: record.name)
            }
            BrainLog.line("skills: store at cap — dropped \(removable.count) oldest imported skill(s)")
        }

        records.sort { $0.name < $1.name }
        importedSkills = records
        ImportedSkills.save(records)

        BrainLog.line(
            "skills: install \(sourceLabel) — +\(outcome.newCount) new, \(outcome.updatedCount) updated, "
                + "\(outcome.rejectedCount) rejected, \(outcome.bundledCollisions) bundled name collision(s); "
                + "\(records.count)/\(ImportedSkills.maximumSkillCount) installed"
        )
        print("📚 Skills: \(sourceLabel) → +\(outcome.newCount) new / \(outcome.updatedCount) updated / \(records.count) total")
        return outcome
    }

    /// M12 — re-fetch ONE skill's SKILL.md from its source (cheap: a single
    /// raw download, no tree listing).
    @discardableResult
    func resyncImportedSkill(id skillID: UUID) async -> Bool {
        guard let existing = importedSkills.first(where: { $0.id == skillID }),
              let reference = ImportedSkills.repositoryReference(from: existing.source) else {
            return false
        }
        guard let rawSkillFile = await ImportedSkills.fetchSkillBody(
            owner: reference.owner,
            repo: reference.repo,
            branch: existing.branch,
            path: existing.sourcePath
        ), let parsed = ImportedSkills.parseSkillFile(rawSkillFile) else {
            BrainLog.line("skills: re-sync failed for \(existing.name) (\(existing.source))")
            return false
        }

        var body = parsed.body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return false }
        if body.utf8.count > ImportedSkills.maximumBodyUTF8Bytes {
            body = String(decoding: Data(body.utf8.prefix(ImportedSkills.maximumBodyUTF8Bytes)), as: UTF8.self)
        }
        var summary = (parsed.fields["description"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if summary.isEmpty { summary = existing.summary }

        var updated = existing
        updated.summary = summary
        updated.body = body
        updated.license = parsed.fields["license"] ?? existing.license
        updated.updatedAt = Date()

        guard let index = importedSkills.firstIndex(where: { $0.id == skillID }) else { return false }
        importedSkills[index] = updated
        ImportedSkills.save(importedSkills)
        ImportedSkills.writeMirrorFile(for: updated)
        BrainLog.line("skills: re-synced \(updated.name) from \(updated.source)")
        print("📚 Skills: re-synced \(updated.name) from \(updated.source)")
        return true
    }

    func removeImportedSkill(id skillID: UUID) {
        guard let removed = importedSkills.first(where: { $0.id == skillID }) else { return }
        importedSkills.removeAll { $0.id == skillID }
        ImportedSkills.save(importedSkills)
        ImportedSkills.removeMirrorFile(named: removed.name)
        print("📚 Skills: removed \(removed.name)")
    }
}

// MARK: - Bench

/// `jarvis bench skills`, local edition: no model call, no seed, no quota.
///
/// What it honestly measures is the thing that actually costs the user —
/// how many bytes every turn pays for the catalog, and which installed
/// skills never fire (dead weight in that budget). Judging whether a skill
/// made an answer BETTER needs a model call per sample, which is exactly
/// what the M13 evaluator and M14 learning loop exist to spend properly;
/// pretending a string match is accuracy would be the dishonest version.
enum SkillBench {

    private static let matchCountsKey = "clickySkillMatchCounts"

    /// Called once per turn that injected at least one skill body.
    static func recordMatched(names: [String]) {
        guard !names.isEmpty else { return }
        var counts = UserDefaults.standard.dictionary(forKey: matchCountsKey) as? [String: Int] ?? [:]
        for name in names {
            counts[name, default: 0] += 1
        }
        UserDefaults.standard.set(counts, forKey: matchCountsKey)
    }

    static var matchCounts: [String: Int] {
        UserDefaults.standard.dictionary(forKey: matchCountsKey) as? [String: Int] ?? [:]
    }

    static func resetCounts() {
        UserDefaults.standard.removeObject(forKey: matchCountsKey)
    }

    /// The whole report in one value so the Skills page renders numbers,
    /// not prose assembled in a view.
    struct Report: Equatable {
        let bundledCount: Int
        let installedCount: Int
        let catalogUTF8Bytes: Int
        let estimatedCatalogTokens: Int
        let matchedSkillNames: [String]
        let neverMatchedInstalledCount: Int
    }

    static func report(catalogBlock: String, installedNames: [String]) -> Report {
        let counts = matchCounts
        let matched = counts.keys.sorted()
        let neverMatched = installedNames.filter { counts[$0] == nil }.count
        return Report(
            bundledCount: BundledSkills.all.count,
            installedCount: installedNames.count,
            catalogUTF8Bytes: ImportedSkills.utf8Length(of: catalogBlock),
            estimatedCatalogTokens: ImportedSkills.estimatedTokens(forUTF8Bytes: ImportedSkills.utf8Length(of: catalogBlock)),
            matchedSkillNames: matched,
            neverMatchedInstalledCount: neverMatched
        )
    }
}
