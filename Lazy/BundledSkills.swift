//
//  BundledSkills.swift
//  Clicky
//
//  M4 B2 — the 38 bundled MIT reference skills (25 hermes root + 11
//  integrations + 2 bundled; © Nous Research 2025, blender-toolkit via
//  dev-gom marketplace — see NOTICE.md). Data lives in the GENERATED
//  BundledSkills+Hermes / +Work files (do not hand-edit those).
//
//  How skills reach the brain (locked design — 353KB total can never ride
//  along on every request):
//    1. catalog (name + one-liner, ~4KB) is always part of the system prompt
//    2. full body is injected into the request ONLY when the user's message
//       locally matches the skill (name mention or ≥2 description keywords)
//    3. every skill is also written to Application Support/skills/ so the
//       user can read the raw markdown in Finder
//

import Foundation

enum BundledSkills {

    // MARK: - Entry

    /// One bundled skill: catalog metadata + full markdown body.
    struct Entry: Identifiable {
        let name: String
        let description: String
        let body: String
        var id: String { name }
    }

    // MARK: - Caps

    /// Matched skills injected into one request (top scores win).
    static let maximumMatchedSkillCount = 2
    /// Per-skill body cap for injection — keeps free-tier requests sane.
    static let maximumInjectedBodyUTF8Bytes = 16_384
    /// Description keywords shorter than this are too generic to match on.
    static let minimumKeywordLength = 6
    /// Score a direct name mention gets (= an automatic match on its own).
    private static let nameMatchScore = 3

    // MARK: - Catalog

    /// All bundled skills: 25 hermes root + 11 integrations + 2 bundled.
    static var all: [Entry] { bundledHermesEntries + bundledWorkEntries }

    /// The always-on catalog block for the system prompt (name + one-liner).
    static func catalogBlock() -> String {
        let catalogLines = all
            .map { "- \($0.name): \($0.description)" }
            .joined(separator: "\n")
        return """
        bundled skills catalog (built into the app; © Nous Research, MIT):
        \(catalogLines)
        """
    }

    // MARK: - Local matching + injection

    /// Local, free match for injection: a word-boundary name mention (score
    /// 3) or keyword overlap with the description (1 each, 6+ letters).
    /// Keeps skills whose score ≥ 2 (a name alone, or two real keywords),
    /// top 2 by score. Pure string work — no brain call, no network.
    /// Bundled skills whose body documents tools this app doesn't have.
    /// The Hermes `spotify` skill drives Spotify through seven Web-API tools
    /// (`spotify_search`, `spotify_playback`, …); injected into a turn it
    /// taught the brain a toolset that doesn't exist here and pushed "play X"
    /// asks into long GUI runs. Playback is the instant `[TASK:play <what>]`
    /// path instead, so the body is never injected (it still lists in Home).
    static let injectionExcludedNames: Set<String> = ["spotify"]

    static func matchingEntries(forMessage message: String) -> [Entry] {
        matchingEntries(in: all, forMessage: message)
    }

    /// The same match over an arbitrary catalog — M12 hands this the bundled
    /// + imported list so ONE matcher serves both stores.
    ///
    /// The name test used to build an `NSRegularExpression` per entry per
    /// message (38 compilations on MainActor for every turn, and M4.5d
    /// already named per-message regex compilation as a stall suspect). It
    /// is now a plain scan with `\b` semantics written out explicitly:
    /// identical behaviour, and at ~98 entries it stops being a cost worth
    /// measuring.
    static func matchingEntries(in entries: [Entry], forMessage message: String) -> [Entry] {
        let loweredMessage = message.lowercased()
        var scoredEntries: [(score: Int, entry: Entry)] = []

        for entry in entries where !injectionExcludedNames.contains(entry.name) {
            var score = 0
            if containsWordBoundary(loweredMessage, name: entry.name.lowercased()) {
                score += nameMatchScore
            }

            let keywordTokens = Set(
                entry.description
                    .lowercased()
                    .split(whereSeparator: { !$0.isLetter })
                    .map(String.init)
                    .filter { $0.count >= minimumKeywordLength }
            )
            for keyword in keywordTokens where loweredMessage.contains(keyword) {
                score += 1
            }

            if score >= 2 {
                scoredEntries.append((score, entry))
            }
        }

        return scoredEntries
            .sorted { lhs, rhs in
                lhs.score != rhs.score ? lhs.score > rhs.score : lhs.entry.name < rhs.entry.name
            }
            .prefix(maximumMatchedSkillCount)
            .map { $0.entry }
    }

    /// `\b<name>\b` written out without a regex: a boundary is a position
    /// where wordness changes, and `\w` means letter, digit or `_`. Start
    /// and end of the haystack count as non-word, which is what makes the
    /// boundary fire at the edges of a message. Behaviour is byte-identical
    /// to the old `NSRegularExpression(pattern: "\\b…\\b")`.
    private static func containsWordBoundary(_ haystack: String, name: String) -> Bool {
        guard !name.isEmpty else { return false }
        let nameStartsOnWord = isWordCharacter(name[name.startIndex])
        let nameEndsOnWord = isWordCharacter(name[name.index(before: name.endIndex)])

        var cursor = haystack.startIndex
        while let range = haystack.range(of: name, range: cursor..<haystack.endIndex) {
            let before = range.lowerBound == haystack.startIndex
                ? nil
                : haystack[haystack.index(before: range.lowerBound)]
            let after = range.upperBound == haystack.endIndex
                ? nil
                : haystack[range.upperBound]
            let leadingBoundary = (before.map { isWordCharacter($0) } ?? false) != nameStartsOnWord
            let trailingBoundary = (after.map { isWordCharacter($0) } ?? false) != nameEndsOnWord
            if leadingBoundary, trailingBoundary { return true }
            // Strictly increasing each pass, so the scan always terminates.
            cursor = haystack.index(after: range.lowerBound)
        }
        return false
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    /// The "skill reference (name):" sections appended to the brain prompt
    /// for matched skills (bodies capped). nil = nothing to inject.
    static func injectionBlock(for entries: [Entry]) -> String? {
        guard !entries.isEmpty else { return nil }
        let sections = entries.map { entry -> String in
            var bodyText = entry.body
            if bodyText.utf8.count > maximumInjectedBodyUTF8Bytes {
                let truncatedBytes = Data(bodyText.utf8.prefix(maximumInjectedBodyUTF8Bytes))
                bodyText = String(decoding: truncatedBytes, as: UTF8.self)
                    + "\n…(skill reference truncated at \(maximumInjectedBodyUTF8Bytes / 1024)KB)"
            }
            return "skill reference (\(entry.name)):\n\(bodyText)"
        }
        return sections.joined(separator: "\n\n")
    }

    // MARK: - On-disk install

    /// Writes each skill to Application Support/skills/<name>.md the first
    /// time it's missing — source of truth stays the embedded strings; the
    /// files are for browsing/editing by hand (a later restart does NOT
    /// overwrite user edits, only fills gaps).
    static func installBundledSkillFilesIfNeeded() {
        guard let skillsDirectory = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("com.yourcompany.leanring-buddy", isDirectory: true)
            .appendingPathComponent("skills", isDirectory: true) else {
            return
        }
        do {
            try FileManager.default.createDirectory(at: skillsDirectory, withIntermediateDirectories: true)
        } catch {
            print("📚 Bundled skills: could not create \(skillsDirectory.path) — \(error.localizedDescription)")
            return
        }

        var installedFileCount = 0
        for entry in all {
            let skillFileURL = skillsDirectory.appendingPathComponent("\(entry.name).md")
            guard !FileManager.default.fileExists(atPath: skillFileURL.path) else { continue }
            do {
                try entry.body.write(to: skillFileURL, atomically: true, encoding: .utf8)
                installedFileCount += 1
            } catch {
                print("📚 Bundled skills: could not write \(entry.name).md — \(error.localizedDescription)")
            }
        }
        if installedFileCount > 0 {
            print("📚 Bundled skills: installed \(installedFileCount) skill file(s) to \(skillsDirectory.path)")
        }
    }
}
