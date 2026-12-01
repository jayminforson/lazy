//
//  MemoryStore.swift
//  Clicky
//
//  M15 — long-horizon memory (OpenJarvis capability 4).
//
//  Port of OpenJarvis's default memory path: pick a folder → chunk it →
//  SQLite FTS5 (BM25) → threshold-gated top-k retrieval injected into the
//  prompt with source attribution. Every semantic here was read from their
//  source rather than guessed — docs/architecture/memory.md,
//  tools/storage/chunking.py, tools/storage/context.py,
//  tools/storage/ingest.py, security/file_policy.py, and
//  rust/crates/openjarvis-tools/src/storage/sqlite.rs (the real store; the
//  Python sqlite.py delegates to it) — and their retrieve SQL was probe-
//  validated against this machine's system SQLite before it went in here.
//
//  Strict $0: system SQLite (import SQLite3, same as MailStore), no network,
//  no credential, no model call. Indexing is button-driven and never runs on
//  a turn; retrieval is one local query on the turn path.
//
//  Caps are deliberately tighter than OpenJarvis's defaults (their top_k 5,
//  2048 whitespace-token budget ≈ 12 KB): the standing latency rule bounds
//  this port at top-3 and 1.5 KB of injected bytes.
//
//  Divergences from the reference, all documented in AGENTS.md:
//  • min_score 0.0 — their ContextConfig CODE default. Their docs' example
//    writes 0.1, but the probe showed 0.1 drops idf = 0 matches (score lands
//    exactly on 0.0 for mid-frequency terms), i.e. valid matches.
//  • One folder per index run: sources outside the chosen folder drop out.
//    Their CLI accumulates across paths; this UI is single-folder.
//  • Deleted files drop at the next run; a file that still exists but was
//    skipped this run (grew past the cap, went unreadable) keeps its last
//    good chunks rather than losing memory to a transient failure.
//  • Safety guards they don't have: 5 MB per file, 5 000 files, and a
//    NUL-byte binary skip — bounded work on an Intel laptop.
//  • Their durable-FACT store (memory/service.py, LLM-extracted facts with
//    trust tiers) is NOT ported: that is a per-session model spend, not
//    document memory. Only the document half of their Memory pillar is.
//

import Foundation
import PDFKit
import SQLite3

enum MemoryStore {

    // MARK: - Caps and constants

    /// OpenJarvis ChunkConfig defaults (chunking.py) — whitespace tokens.
    nonisolated static let chunkSize = 512
    nonisolated static let chunkOverlap = 64
    nonisolated static let minimumChunkSize = 50

    /// Their retrieve top_k is 5; this port takes 3 (user-approved plan).
    nonisolated static let maximumHits = 3
    /// Hard ceiling on injected bytes. Their budget is 2048 whitespace
    /// tokens — far more than this plan approved — and it counts tokens
    /// while we count bytes, because bytes are what actually move the
    /// prompt.
    nonisolated static let maximumContextBytes = 1536
    /// `score >= minScore` — OpenJarvis's ContextConfig code default (0.0):
    /// drops only negatively-ranked (corpus-common) matches while keeping
    /// idf = 0 matches, which their docs' example value of 0.1 would lose.
    nonisolated static let minimumScore = 0.0
    /// A fragment shorter than this is noise, not context — stop filling
    /// the budget instead of appending a source tag with nothing behind it.
    nonisolated static let minimumPieceBytes = 80

    /// Clicky-only guards (their ingest has no caps): bounded work per run.
    nonisolated static let maximumFileBytes = 5_000_000
    nonisolated static let maximumIndexedFiles = 5_000

    nonisolated static let folderDefaultsKey = "clickyMemoryFolderPath"
    nonisolated static let lastIndexedDefaultsKey = "clickyMemoryLastIndexedAt"

    /// Verbatim from their build_context_message (context.py).
    private nonisolated static let contextHeader =
        "The following context was retrieved from the knowledge base. Use it to inform your response, citing sources where applicable:"

    // MARK: - Queues and connections

    /// Two queues, two connections: WAL lets a chat turn's read run while a
    /// folder re-index writes, so the turn path never waits behind indexing
    /// (the M13 online-path rule — indexing must cost a chat nothing).
    nonisolated private static let indexQueue = DispatchQueue(label: "clicky.memory-index", qos: .utility)
    nonisolated private static let searchQueue = DispatchQueue(label: "clicky.memory-search", qos: .userInitiated)

    /// Plain memory by design: each variable is touched only from inside its
    /// own queue's blocks (same pattern as MainThreadStallReporter).
    nonisolated(unsafe) private static var indexConnection: OpaquePointer?
    nonisolated(unsafe) private static var searchConnection: OpaquePointer?

    /// SQLITE_TRANSIENT copy semantics for Swift string binds (MailStore's).
    nonisolated private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    nonisolated private static var storageDirectoryURL: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.yourcompany.leanring-buddy", isDirectory: true)
    }

    nonisolated private static var databaseURL: URL {
        storageDirectoryURL.appendingPathComponent("memory.db")
    }

    // MARK: - Status (Settings card)

    struct Status: Sendable {
        let folderPath: String?
        let fileCount: Int
        let chunkCount: Int
        let lastIndexedAt: Date?
    }

    /// Read once when the Settings page appears. Touches the store only when
    /// a folder is configured AND the database exists — with nothing set up
    /// this is one defaults read and no file is ever created (memory.db
    /// comes into being only on an explicit Index press).
    nonisolated static func status() -> Status {
        let folder = UserDefaults.standard.string(forKey: folderDefaultsKey)
        let lastIndexed = UserDefaults.standard.double(forKey: lastIndexedDefaultsKey)
        let lastDate: Date? = lastIndexed > 0 ? Date(timeIntervalSince1970: lastIndexed) : nil
        guard let folder, FileManager.default.fileExists(atPath: databaseURL.path) else {
            return Status(folderPath: folder, fileCount: 0, chunkCount: 0, lastIndexedAt: lastDate)
        }
        return searchQueue.sync { () -> Status in
            guard let db = openSearchConnection() else {
                return Status(folderPath: folder, fileCount: 0, chunkCount: 0, lastIndexedAt: lastDate)
            }
            let chunks = scalar(db, "SELECT COUNT(*) FROM documents") ?? 0
            let files = scalar(db, "SELECT COUNT(DISTINCT source) FROM documents") ?? 0
            return Status(folderPath: folder, fileCount: files, chunkCount: chunks, lastIndexedAt: lastDate)
        }
    }

    // MARK: - Retrieval (turn path)

    struct Hit: Sendable {
        let content: String
        let source: String
        let score: Double
    }

    /// OpenJarvis's retrieve, ported: split the query on non-alphanumerics
    /// (their rust `split(|c: char| !c.is_alphanumeric())` — apostrophes and
    /// punctuation can never reach the FTS5 MATCH grammar, which is the
    /// exact bug their tests pin), OR-join, BM25 with their content/source
    /// weights, best first. Local and bounded: one prepared statement.
    nonisolated static func search(query: String, limit: Int = maximumHits) -> [Hit] {
        let words = query
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !words.isEmpty, FileManager.default.fileExists(atPath: databaseURL.path) else { return [] }
        let match = words.joined(separator: " OR ")

        return searchQueue.sync { () -> [Hit] in
            guard let db = openSearchConnection() else { return [] }
            let sql = """
                SELECT d.content, d.source,
                       bm25(documents_fts, 1.0, 0.5) * -1 as score
                FROM documents_fts f
                JOIN documents d ON d.rowid = f.rowid
                WHERE documents_fts MATCH ?1
                ORDER BY bm25(documents_fts, 1.0, 0.5)
                LIMIT ?2;
                """
            var stmt: OpaquePointer? = nil
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                BrainLog.line("mem: search prepare failed — \(String(cString: sqlite3_errmsg(db)))")
                return []
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, match, -1, sqliteTransient)
            sqlite3_bind_int64(stmt, 2, Int64(limit))
            var hits: [Hit] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                hits.append(Hit(
                    content: rowString(stmt, 0),
                    source: rowString(stmt, 1),
                    score: sqlite3_column_double(stmt, 2)
                ))
            }
            return hits
        }
    }

    /// The injection block for one turn — their `inject_context` narrowed
    /// to documents (the facts subsystem is not ported): retrieve, drop
    /// negatively-ranked matches, fill the byte budget, format with source
    /// attribution. Returns nil when nothing qualifies, so a turn with no
    /// match adds ZERO bytes to the prompt — the same invariant M12 (empty
    /// skill install) and M14 (no approved guidance) hold.
    nonisolated static func memoryContextBlock(for message: String) -> String? {
        // Cheapest gate first: no folder chosen ⇒ no store has ever been
        // created — one defaults read, no file, no query.
        guard UserDefaults.standard.string(forKey: folderDefaultsKey) != nil else { return nil }
        let hits = search(query: message).filter { $0.score >= minimumScore }
        guard !hits.isEmpty else { return nil }

        var pieces: [String] = []
        var usedBytes = 0
        for hit in hits.prefix(maximumHits) {
            let separatorBytes = pieces.isEmpty ? 0 : 2
            let remaining = maximumContextBytes - usedBytes - separatorBytes
            guard remaining >= minimumPieceBytes else { break }
            var piece = "[Source: \(hit.source)] \(hit.content)"
            if piece.utf8.count > remaining {
                piece = truncated(piece, toByteCount: remaining)
                guard piece.utf8.count >= minimumPieceBytes else { break }
            }
            pieces.append(piece)
            usedBytes += separatorBytes + piece.utf8.count
        }
        guard !pieces.isEmpty else { return nil }

        let block = contextHeader + "\n\n" + pieces.joined(separator: "\n\n")
        // Evidence channel (M4.5d rule): log the injection with a scrubbed
        // query excerpt — never the raw text, never a console print.
        BrainLog.line(
            "mem: \(pieces.count) hit(s), \(block.utf8.count) bytes for \""
                + "\(EfficiencyLedger.scrubbedExcerpt(String(message.prefix(80))))\""
        )
        return block
    }

    // MARK: - Indexing (button-driven, off the turn path)

    struct IndexResult: Sendable {
        let indexedFiles: Int
        let skippedFiles: Int
        let chunkCount: Int
        let seconds: Double
        let failure: String?
    }

    /// Runs the whole re-index on `indexQueue` (never the main actor): the
    /// walk, the reads, the chunking and the store writes all happen there,
    /// and the UI awaits this from a detached task.
    nonisolated static func reindex(folderPath: String) -> IndexResult {
        indexQueue.sync { performReindex(folderPath: folderPath) }
    }

    /// Must run on `indexQueue` — no nested sync (that would deadlock the
    /// queue) and `indexConnection` is only ever touched here.
    nonisolated private static func performReindex(folderPath: String) -> IndexResult {
        let startedAt = Date()
        let root = URL(fileURLWithPath: folderPath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path) else {
            return IndexResult(indexedFiles: 0, skippedFiles: 0, chunkCount: 0, seconds: 0,
                               failure: "that folder no longer exists")
        }

        // Walk — their ingest_path rules: hidden files/dirs skipped by the
        // enumerator option, plus their skip-dir set, binary extensions and
        // the sensitive-file policy (a symlink must not smuggle a secret in
        // under an innocent name — they check the resolved path too).
        var fileURLs: [URL] = []
        var skipped = 0
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else {
            return IndexResult(indexedFiles: 0, skippedFiles: 0, chunkCount: 0, seconds: 0,
                               failure: "couldn't read that folder")
        }

        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true {
                if shouldSkipDirectory(url.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values?.isRegularFile == true else { continue }
            if isSensitiveFile(url) { skipped += 1; continue }
            if binaryExtensions.contains(url.pathExtension.lowercased()) { skipped += 1; continue }
            if let size = values?.fileSize, size > maximumFileBytes { skipped += 1; continue }
            if fileURLs.count >= maximumIndexedFiles { skipped += 1; continue }
            fileURLs.append(url)
        }
        fileURLs.sort { $0.path < $1.path }

        // Read + chunk everything BEFORE touching the store, so a read
        // failure can never leave a half-updated source behind.
        var chunksBySource: [(source: String, chunks: [String])] = []
        for url in fileURLs {
            guard let text = readText(at: url) else { skipped += 1; continue }
            chunksBySource.append((source: url.path, chunks: chunkText(text)))
        }

        // Store — their replace_source per file (one transaction each), plus
        // stale-source cleanup. Their ingest only appends, so re-running it
        // duplicates every chunk; this run instead makes the store reflect
        // THE chosen folder exactly.
        var storeFailure: String?
        var insertedChunks = 0
        guard let db = openIndexConnection() else {
            return IndexResult(indexedFiles: 0, skippedFiles: skipped, chunkCount: 0, seconds: 0,
                               failure: "cannot open the memory store")
        }

        var existing = Set<String>()
        var listStmt: OpaquePointer? = nil
        if sqlite3_prepare_v2(db, "SELECT DISTINCT source FROM documents;", -1, &listStmt, nil) == SQLITE_OK,
           let listStmt {
            while sqlite3_step(listStmt) == SQLITE_ROW {
                if let pointer = sqlite3_column_text(listStmt, 0) {
                    existing.insert(String(cString: pointer))
                }
            }
            sqlite3_finalize(listStmt)
        }

        let current = Set(chunksBySource.map { $0.source })
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        for source in existing where !current.contains(source) {
            // Gone file, or a source outside this folder (folder switched) —
            // both mean "not part of this index any more". A file that still
            // exists under the root but was skipped this run keeps its last
            // good chunks: a transient read failure must not erase memory.
            let stillExists = FileManager.default.fileExists(atPath: source)
            let underRoot = source == root.path || source.hasPrefix(rootPrefix)
            guard !stillExists || !underRoot else { continue }
            if let error = replaceSource(source, chunks: [], db: db) {
                storeFailure = error
                break
            }
        }

        if storeFailure == nil {
            for entry in chunksBySource {
                if let error = replaceSource(entry.source, chunks: entry.chunks, db: db) {
                    storeFailure = error
                    break
                }
                insertedChunks += entry.chunks.count
            }
        }

        let elapsed = Date().timeIntervalSince(startedAt)
        if let storeFailure {
            BrainLog.line("mem: index failed — \(storeFailure)")
            return IndexResult(indexedFiles: 0, skippedFiles: skipped, chunkCount: 0,
                               seconds: elapsed, failure: storeFailure)
        }

        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastIndexedDefaultsKey)
        let shortenedRoot = shortenedPath(root.path)
        BrainLog.line(
            "mem: indexed \(chunksBySource.count) file(s), \(insertedChunks) chunk(s) "
                + "in \(String(format: "%.1f", elapsed))s, skipped \(skipped) — \(shortenedRoot)"
        )
        return IndexResult(indexedFiles: chunksBySource.count, skippedFiles: skipped,
                           chunkCount: insertedChunks, seconds: elapsed, failure: nil)
    }

    /// Their `replace_source`, ported: one transaction — delete this
    /// source's FTS rows by rowid (their exact rust SQL), delete its
    /// documents rows, insert the new chunks with synced rowids. Empty
    /// `chunks` = delete-only, which is how an emptied file or a stale
    /// source leaves the index.
    nonisolated private static func replaceSource(_ source: String, chunks: [String], db: OpaquePointer) -> String? {
        if let error = execute(db, "BEGIN IMMEDIATE;") { return error }
        var failure = execute(
            db,
            "DELETE FROM documents_fts WHERE rowid IN (SELECT rowid FROM documents WHERE source = ?);",
            [source]
        ) ?? execute(db, "DELETE FROM documents WHERE source = ?;", [source])
        if failure == nil {
            for chunk in chunks {
                failure = execute(
                    db,
                    "INSERT INTO documents (id, content, source, metadata) VALUES (?, ?, ?, '{}');",
                    [UUID().uuidString, chunk, source]
                )
                if failure != nil { break }
                let rowid = sqlite3_last_insert_rowid(db)
                failure = execute(
                    db,
                    "INSERT INTO documents_fts (rowid, content, source) VALUES (\(rowid), ?, ?);",
                    [chunk, source]
                )
                if failure != nil { break }
            }
        }
        if let failure {
            _ = execute(db, "ROLLBACK;")
            return failure
        }
        return execute(db, "COMMIT;")
    }

    // MARK: - Chunking (chunking.py, ported faithfully)

    /// Their `chunk_text`: split on blank lines, accumulate whitespace
    /// tokens up to 512, keep 64 tokens of overlap across flushes, preserve
    /// paragraph boundaries when a buffer can stand alone, rebalance an
    /// oversized window so a sub-floor tail is not stranded, and always
    /// emit the final buffer — a short last paragraph must not be lost
    /// (their #754 fix). Chunks are whitespace-normalized joins, exactly as
    /// `" ".join(current_tokens)` produces.
    nonisolated static func chunkText(_ text: String) -> [String] {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }

        let paragraphs = text.components(separatedBy: "\n\n")
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        var chunks: [String] = []
        var current: [Substring] = []
        var forceFinalChunk = false

        func emitCurrent() {
            chunks.append(current.joined(separator: " "))
            let keep = min(chunkOverlap, max(0, current.count - 1))
            current = keep > 0 ? Array(current.suffix(keep)) : []
            forceFinalChunk = false
        }

        for paragraph in paragraphs {
            let paraTokens = paragraph.split { $0.isWhitespace }
            let wouldOverflow = current.count + paraTokens.count > chunkSize
            var preserveSequence = forceFinalChunk
            if !current.isEmpty && wouldOverflow {
                if current.count >= minimumChunkSize {
                    emitCurrent()
                } else {
                    // A sub-floor lead-in stays attached to what follows
                    // instead of being flushed as a stub.
                    preserveSequence = true
                }
            }

            var paraIndex = 0
            while paraIndex < paraTokens.count {
                let capacity = chunkSize - current.count
                let remaining = paraTokens.count - paraIndex
                if remaining <= capacity {
                    current.append(contentsOf: paraTokens[paraIndex...])
                    paraIndex = paraTokens.count
                    forceFinalChunk = preserveSequence
                    break
                }
                var take = capacity
                let remainder = remaining - take
                let windowOverlap = min(chunkOverlap, max(0, chunkSize - 1))
                let tailSize = windowOverlap + remainder
                if preserveSequence && tailSize < minimumChunkSize {
                    // Rebalance the two windows when both can satisfy the
                    // minimum; otherwise the preservation flag keeps the
                    // unavoidable short tail rather than losing content.
                    let shift = minimumChunkSize - tailSize
                    if current.count + take - shift >= minimumChunkSize {
                        take -= shift
                    }
                }
                current.append(contentsOf: paraTokens[paraIndex..<(paraIndex + take)])
                paraIndex += take
                emitCurrent()
                forceFinalChunk = preserveSequence
            }
        }

        if !current.isEmpty {
            chunks.append(current.joined(separator: " "))
        }
        return chunks
    }

    // MARK: - File reading and skip rules (ingest.py + file_policy.py)

    /// Their `_SKIP_DIRS`, verbatim (dot-dirs are already skipped by the
    /// enumerator's `.skipsHiddenFiles` option; kept for parity).
    nonisolated private static let skippedDirectoryNames: Set<String> = [
        "__pycache__", ".git", ".hg", ".svn", "node_modules", ".venv",
        "venv", ".tox", ".mypy_cache", ".ruff_cache", ".pytest_cache",
        "__pypackages__", ".eggs"
    ]

    nonisolated private static func shouldSkipDirectory(_ name: String) -> Bool {
        name.hasPrefix(".") || skippedDirectoryNames.contains(name) || name.hasSuffix(".egg-info")
    }

    /// Their binary-extension skip list, verbatim (their entries carry the
    /// leading dot; `pathExtension` doesn't, so the dots are dropped here).
    nonisolated private static let binaryExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "bmp", "ico", "mp3", "mp4", "wav",
        "avi", "mov", "zip", "tar", "gz", "bz2", "7z", "exe", "dll", "so",
        "dylib", "o", "pyc", "pyo", "class", "wasm"
    ]

    /// Their `DEFAULT_SENSITIVE_PATTERNS`, verbatim.
    nonisolated private static let sensitivePatterns: [String] = [
        ".env", ".env.*", "*.env", ".secret", "*.secrets", "credentials.*",
        "*.pem", "*.key", "*.p12", "*.pfx", "*.jks", "id_rsa", "id_ed25519",
        ".htpasswd", ".pgpass", ".netrc", ".git-credentials", "credentials",
        "shadow", "gshadow", "pass.txt", "password.txt", "passwords.txt"
    ]

    /// Their `is_sensitive_file`, simplified: patterns are checked against
    /// the file name AND the full path (their `_is_sensitive_file_py` does
    /// both), plus the resolved path so a symlink chain cannot dodge a
    /// sensitive name. Their incremental 40-hop link walk collapses to
    /// `resolvingSymlinksInPath` — the final target is what a reader would
    /// actually open, which is the exposure that matters.
    nonisolated private static func isSensitiveFile(_ url: URL) -> Bool {
        let path = url.path
        let name = url.lastPathComponent
        let resolvedURL = url.resolvingSymlinksInPath()
        let resolved = resolvedURL.path
        let resolvedName = resolvedURL.lastPathComponent
        for pattern in sensitivePatterns {
            if globMatch(pattern, against: name) || globMatch(pattern, against: path)
                || globMatch(pattern, against: resolved) || globMatch(pattern, against: resolvedName) {
                return true
            }
        }
        return false
    }

    /// fnmatch for this pattern set: every pattern contains at most ONE `*`
    /// (their list is fixed), `*` matches any characters including `/`
    /// (their fnmatch call has no FNM_PATHNAME), and a pattern without `*`
    /// is an exact match.
    nonisolated private static func globMatch(_ pattern: String, against text: String) -> Bool {
        guard let starIndex = pattern.firstIndex(of: "*") else { return pattern == text }
        let prefix = String(pattern[..<starIndex])
        let suffix = String(pattern[pattern.index(after: starIndex)...])
        guard text.hasPrefix(prefix) else { return false }
        guard suffix.isEmpty || text.hasSuffix(suffix) else { return false }
        return text.count >= prefix.count + suffix.count
    }

    /// Their `read_document`: UTF-8 with latin-1 fallback, PDF via PDFKit
    /// (their pdfplumber) with pages joined by blank lines. Clicky-only
    /// guard: a NUL byte in the first 4 KB means this is a binary whose
    /// extension their skip list doesn't know — indexing it would poison
    /// the store with decoded garbage.
    nonisolated private static func readText(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if url.pathExtension.lowercased() == "pdf" {
            guard let document = PDFDocument(data: data) else { return nil }
            var pages: [String] = []
            for index in 0..<document.pageCount {
                if let text = document.page(at: index)?.string, !text.isEmpty {
                    pages.append(text)
                }
            }
            return pages.joined(separator: "\n\n")
        }
        if data.prefix(4096).contains(0) { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    // MARK: - SQLite plumbing

    /// Their schema, verbatim from rust sqlite.rs (the Python DDL adds a
    /// NOT NULL the rust side doesn't have; the rust side is what runs).
    /// The metadata column stays because their store writes it — this port
    /// never varies it (no facts/provenance subsystem), so inserts bind '{}'.
    private nonisolated static let schemaSQL = """
        CREATE TABLE IF NOT EXISTS documents (
            id       TEXT PRIMARY KEY,
            content  TEXT NOT NULL,
            source   TEXT DEFAULT '',
            metadata TEXT DEFAULT '{}',
            created_at REAL DEFAULT (julianday('now'))
        );
        CREATE VIRTUAL TABLE IF NOT EXISTS documents_fts
        USING fts5(content, source, tokenize='porter unicode61');
        """

    /// Fresh connection + pragmas + schema. OpenJarvis's rust `new()`:
    /// WAL and a 10 s busy timeout (#756 — a reader must never wait on a
    /// writer), best-effort like theirs. `synchronous=NORMAL` is MailStore's
    /// M9.3 lesson carried over: in WAL it drops the per-commit fsync, and a
    /// re-index is a bulk write that must not stall behind disk syncs.
    /// Callers must already be running on the owning queue.
    nonisolated private static func openConnection() -> OpaquePointer? {
        try? FileManager.default.createDirectory(at: storageDirectoryURL, withIntermediateDirectories: true)
        var db: OpaquePointer? = nil
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &db, flags, nil) == SQLITE_OK, let opened = db else {
            BrainLog.line("mem: cannot open \(databaseURL.path)")
            return nil
        }
        execPragma(opened, "PRAGMA journal_mode=WAL;")
        execPragma(opened, "PRAGMA busy_timeout=10000;")
        execPragma(opened, "PRAGMA synchronous=NORMAL;")
        var schemaError: UnsafeMutablePointer<CChar>? = nil
        if sqlite3_exec(opened, schemaSQL, nil, nil, &schemaError) != SQLITE_OK {
            let message = schemaError.map { String(cString: $0) } ?? "unknown"
            BrainLog.line("mem: schema failed — \(message)")
            sqlite3_free(schemaError)
            sqlite3_close(opened)
            return nil
        }
        return opened
    }

    /// Must run on `searchQueue` only.
    nonisolated private static func openSearchConnection() -> OpaquePointer? {
        if let existing = searchConnection { return existing }
        guard let opened = openConnection() else { return nil }
        searchConnection = opened
        return opened
    }

    /// Must run on `indexQueue` only.
    nonisolated private static func openIndexConnection() -> OpaquePointer? {
        if let existing = indexConnection { return existing }
        guard let opened = openConnection() else { return nil }
        indexConnection = opened
        return opened
    }

    nonisolated private static func execPragma(_ db: OpaquePointer, _ sql: String) {
        var errorMessage: UnsafeMutablePointer<CChar>? = nil
        if sqlite3_exec(db, sql, nil, nil, &errorMessage) != SQLITE_OK {
            let message = errorMessage.map { String(cString: $0) } ?? "unknown"
            BrainLog.line("mem: pragma failed — \(message)")
            sqlite3_free(errorMessage)
        }
    }

    /// Runs a statement with string parameters. Returns nil on success or
    /// the SQLite error message — callers surface it instead of swallowing
    /// it (the index result reports it to the card AND brain.log).
    @discardableResult
    nonisolated private static func execute(
        _ db: OpaquePointer,
        _ sql: String,
        _ parameters: [String] = []
    ) -> String? {
        var stmt: OpaquePointer? = nil
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return String(cString: sqlite3_errmsg(db))
        }
        defer { sqlite3_finalize(stmt) }
        for (index, value) in parameters.enumerated() {
            sqlite3_bind_text(stmt, Int32(index + 1), value, -1, sqliteTransient)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            return String(cString: sqlite3_errmsg(db))
        }
        return nil
    }

    nonisolated private static func scalar(_ db: OpaquePointer, _ sql: String) -> Int? {
        var stmt: OpaquePointer? = nil
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    nonisolated private static func rowString(_ stmt: OpaquePointer, _ column: Int32) -> String {
        guard let pointer = sqlite3_column_text(stmt, column) else { return "" }
        return String(cString: pointer)
    }

    // MARK: - Budget helpers

    /// Cuts a piece to the byte budget at a word boundary. Their context.py
    /// DROPS over-budget results instead — but their 2048-token budget
    /// dwarfs a 512-token chunk, so a drop is rare there, while our 1.5 KB
    /// cap (the standing latency rule) would make full-size chunks drop
    /// almost every time and injection would never fire. Truncation keeps
    /// the cap and the feature; `minimumPieceBytes` keeps the result useful.
    nonisolated private static func truncated(_ text: String, toByteCount limit: Int) -> String {
        guard limit > 0 else { return "" }
        var bytes = 0
        var index = text.startIndex
        var lastSpace: String.Index? = nil
        while index < text.endIndex {
            let next = text.index(after: index)
            let characterBytes = text[index..<next].utf8.count
            if bytes + characterBytes > limit { break }
            bytes += characterBytes
            if text[index].isWhitespace { lastSpace = index }
            index = next
        }
        if index == text.endIndex { return text }
        if let lastSpace, lastSpace > text.startIndex {
            return String(text[text.startIndex..<lastSpace])
        }
        return String(text[text.startIndex..<index])
    }

    nonisolated static func shortenedPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        guard path.hasPrefix(home) else { return path }
        return "~" + path.dropFirst(home.count)
    }
}
