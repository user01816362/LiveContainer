//
//  LCDumpSearchIndex.swift
//  LiveContainerSwiftUI
//
//  Thread-safe nonisolated SQLite3 FTS5 search index writer and query engine
//  for LiveContainer's on-device Binary Inspector Dump Store, with a bounded
//  streaming fallback when `search.sqlite` has been pruned.
//

import Foundation
import SQLite3

/// Pure nonisolated SQLite3 FTS5 index builder, query runner, and pruned-index
/// streaming fallback for binary dumps.
enum LCDumpSearchIndex {
    static let databaseFileName = "search.sqlite"
    static let prunableCacheFileNames: Set<String> = [
        "search.sqlite",
        "search.sqlite-wal",
        "search.sqlite-shm",
        "all.jsonl"
    ]

    private static var sqliteTransient: sqlite3_destructor_type {
        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    }

    private static let createTableSQL = """
    CREATE VIRTUAL TABLE IF NOT EXISTS dump_fts USING fts5(
        target_slug,
        scope,
        title,
        body,
        rel_path,
        tokenize='unicode61'
    );
    """

    private static let insertSQL = """
    INSERT INTO dump_fts (target_slug, scope, title, body, rel_path)
    VALUES (?, ?, ?, ?, ?);
    """

    // MARK: - Streaming FTS5 Writer

    /// Single-owner batched SQLite3 FTS5 writer used during background dump creation.
    final class Writer {
        private var db: OpaquePointer?
        private var insertStmt: OpaquePointer?
        private var inTransaction = false
        private var pendingInBatch = 0
        private var totalInserted = 0
        private let batchCommitThreshold = 20_000

        var insertedCount: Int { totalInserted }

        init(databaseURL: URL) throws {
            let fm = FileManager.default
            if fm.fileExists(atPath: databaseURL.path) {
                try? fm.removeItem(at: databaseURL)
            }

            var openedDB: OpaquePointer?
            let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
            let openRC = sqlite3_open_v2(databaseURL.path, &openedDB, flags, nil)
            guard openRC == SQLITE_OK, let db = openedDB else {
                let message = openedDB.flatMap { String(cString: sqlite3_errmsg($0)) }
                    ?? "Unable to open search index (code \(openRC))."
                if let openedDB {
                    sqlite3_close(openedDB)
                }
                throw LCDumpStoreError.sqliteError(message)
            }
            self.db = db

            do {
                // Keep staging build fast and page-cache memory bounded on iOS.
                try execute("PRAGMA journal_mode = OFF;")
                try execute("PRAGMA synchronous = OFF;")
                try execute("PRAGMA temp_store = MEMORY;")
                try execute("PRAGMA cache_size = -2000;")
                try execute(LCDumpSearchIndex.createTableSQL)

                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, LCDumpSearchIndex.insertSQL, -1, &stmt, nil) == SQLITE_OK,
                      let stmt else {
                    throw LCDumpStoreError.sqliteError(String(cString: sqlite3_errmsg(db)))
                }
                self.insertStmt = stmt

                try execute("BEGIN TRANSACTION;")
                self.inTransaction = true
            } catch {
                close()
                throw error
            }
        }

        deinit {
            close()
        }

        func insert(
            targetSlug: String,
            scope: LCDumpSearchScope,
            title: String,
            body: String,
            relativeFilePath: String?
        ) throws {
            guard let db, let stmt = insertStmt else {
                throw LCDumpStoreError.sqliteError("Search index writer is closed.")
            }

            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)

            guard LCDumpSearchIndex.bindText(stmt, index: 1, value: targetSlug) == SQLITE_OK,
                  LCDumpSearchIndex.bindText(stmt, index: 2, value: scope.rawValue) == SQLITE_OK,
                  LCDumpSearchIndex.bindText(stmt, index: 3, value: title) == SQLITE_OK,
                  LCDumpSearchIndex.bindText(stmt, index: 4, value: body) == SQLITE_OK else {
                throw LCDumpStoreError.sqliteError(String(cString: sqlite3_errmsg(db)))
            }

            let bindRelRC: Int32
            if let relativeFilePath, !relativeFilePath.isEmpty {
                bindRelRC = LCDumpSearchIndex.bindText(stmt, index: 5, value: relativeFilePath)
            } else {
                bindRelRC = sqlite3_bind_null(stmt, 5)
            }
            guard bindRelRC == SQLITE_OK else {
                throw LCDumpStoreError.sqliteError(String(cString: sqlite3_errmsg(db)))
            }

            let stepRC = sqlite3_step(stmt)
            guard stepRC == SQLITE_DONE else {
                throw LCDumpStoreError.sqliteError(String(cString: sqlite3_errmsg(db)))
            }

            pendingInBatch += 1
            totalInserted += 1

            if pendingInBatch >= batchCommitThreshold {
                try commitBatchAndBeginNext()
            }
        }

        func finish() throws {
            guard let db else { return }
            defer { close() }

            if inTransaction {
                try execute("COMMIT;")
                inTransaction = false
                pendingInBatch = 0
            }

            if let stmt = insertStmt {
                sqlite3_finalize(stmt)
                insertStmt = nil
            }

            // Merge FTS5 b-tree segments for fast read-only queries.
            _ = sqlite3_exec(db, "INSERT INTO dump_fts(dump_fts) VALUES('optimize');", nil, nil, nil)
        }

        func close() {
            if let stmt = insertStmt {
                sqlite3_finalize(stmt)
                insertStmt = nil
            }
            if let db {
                if inTransaction {
                    _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                    inTransaction = false
                }
                sqlite3_close(db)
                self.db = nil
            }
        }

        private func commitBatchAndBeginNext() throws {
            guard inTransaction else { return }
            try execute("COMMIT;")
            inTransaction = false
            pendingInBatch = 0
            try execute("BEGIN TRANSACTION;")
            inTransaction = true
        }

        private func execute(_ sql: String) throws {
            guard let db else {
                throw LCDumpStoreError.sqliteError("Search index connection is closed.")
            }
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(db, sql, nil, nil, &errPtr)
            if rc != SQLITE_OK {
                let message = errPtr.map { String(cString: $0) }
                    ?? String(cString: sqlite3_errmsg(db))
                if let errPtr {
                    sqlite3_free(errPtr)
                }
                throw LCDumpStoreError.sqliteError(message)
            }
        }
    }

    // MARK: - Search Entry Point

    /// Searches a dump using `<dumpDir>/search.sqlite` when available, or falls back
    /// to bounded streaming file scans when the index has been pruned.
    static func search(
        dumpDirectoryURL: URL,
        query: String,
        scope: LCDumpSearchScope = .all,
        targetSlug: String? = nil,
        limit: Int = 50,
        offset: Int = 0
    ) throws -> [LCDumpSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let safeLimit = max(1, min(limit, 500))
        let safeOffset = max(0, offset)

        let dbURL = dumpDirectoryURL.appendingPathComponent(databaseFileName)
        if FileManager.default.fileExists(atPath: dbURL.path),
           let ftsQuery = makeSafeFTS5Query(trimmed) {
            do {
                return try searchSQLite(
                    databaseURL: dbURL,
                    ftsQuery: ftsQuery,
                    scope: scope,
                    targetSlug: targetSlug,
                    limit: safeLimit,
                    offset: safeOffset
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall back to bounded streaming scan when the SQLite FTS5 index is corrupt,
                // unreadable, or rejects an unusual query expression.
            }
        }

        return try searchStreamingFallback(
            dumpDirectoryURL: dumpDirectoryURL,
            query: trimmed,
            scope: scope,
            targetSlug: targetSlug,
            limit: safeLimit,
            offset: safeOffset
        )
    }

    // MARK: - Safe FTS5 Query Escaping

    /// Extracts Unicode alphanumeric/connector token sequences into a safe FTS5 MATCH
    /// expression, skipping standalone punctuation tokens (`-`, `+`, `*`, `:`, `(`, `)`,
    /// `[`, `]`, `->`, `::`, `//`). Returns `nil` when no searchable FTS5 tokens remain
    /// so callers fall back cleanly to `searchStreamingFallback`.
    static func makeSafeFTS5Query(_ rawQuery: String) -> String? {
        let cleaned = rawQuery.replacingOccurrences(of: "\0", with: "")
        var tokens: [String] = []
        var currentScalars: [UnicodeScalar] = []
        var currentHasAlphanumeric = false

        func flushCurrentToken() {
            if currentHasAlphanumeric, !currentScalars.isEmpty {
                tokens.append(String(String.UnicodeScalarView(currentScalars)))
            }
            currentScalars.removeAll(keepingCapacity: true)
            currentHasAlphanumeric = false
        }

        for scalar in cleaned.unicodeScalars {
            let isAlnum = CharacterSet.alphanumerics.contains(scalar)
            let isConnector = scalar == "_" || scalar.properties.generalCategory == .connectorPunctuation
            if isAlnum || isConnector {
                currentScalars.append(scalar)
                if isAlnum {
                    currentHasAlphanumeric = true
                }
            } else {
                flushCurrentToken()
            }
        }
        flushCurrentToken()

        guard !tokens.isEmpty else { return nil }

        var seen = Set<String>()
        var clauses: [String] = []
        clauses.reserveCapacity(min(tokens.count, 24))
        for token in tokens {
            let key = token.lowercased()
            guard seen.insert(key).inserted else { continue }
            let escaped = token.replacingOccurrences(of: "\"", with: "\"\"")
            clauses.append("{title body} : \"\(escaped)\"*")
            if clauses.count >= 24 {
                break
            }
        }
        return clauses.isEmpty ? nil : clauses.joined(separator: " AND ")
    }

    // MARK: - SQLite3 FTS5 Query Runner

    private static func searchSQLite(
        databaseURL: URL,
        ftsQuery: String,
        scope: LCDumpSearchScope,
        targetSlug: String?,
        limit: Int,
        offset: Int
    ) throws -> [LCDumpSearchHit] {
        guard !ftsQuery.isEmpty else { return [] }

        var openedDB: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        let openRC = sqlite3_open_v2(databaseURL.path, &openedDB, flags, nil)
        guard openRC == SQLITE_OK, let db = openedDB else {
            let message = openedDB.flatMap { String(cString: sqlite3_errmsg($0)) }
                ?? "Unable to open search index (code \(openRC))."
            if let openedDB {
                sqlite3_close(openedDB)
            }
            throw LCDumpStoreError.sqliteError(message)
        }
        defer { sqlite3_close(db) }

        _ = sqlite3_exec(db, "PRAGMA query_only = ON;", nil, nil, nil)

        var whereClauses = ["dump_fts MATCH ?"]
        if scope != .all {
            whereClauses.append("scope = ?")
        }
        if let targetSlug, !targetSlug.isEmpty {
            whereClauses.append("target_slug = ?")
        }

        let sql = """
        SELECT rowid,
               target_slug,
               scope,
               title,
               snippet(dump_fts, 3, '', '', '…', 18),
               rel_path
        FROM dump_fts
        WHERE \(whereClauses.joined(separator: " AND "))
        ORDER BY bm25(dump_fts, 0.0, 0.0, 10.0, 1.0, 0.0)
        LIMIT ? OFFSET ?;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw LCDumpStoreError.sqliteError(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var paramIndex: Int32 = 1
        guard bindText(stmt, index: paramIndex, value: ftsQuery) == SQLITE_OK else {
            throw LCDumpStoreError.sqliteError(String(cString: sqlite3_errmsg(db)))
        }
        paramIndex += 1

        if scope != .all {
            guard bindText(stmt, index: paramIndex, value: scope.rawValue) == SQLITE_OK else {
                throw LCDumpStoreError.sqliteError(String(cString: sqlite3_errmsg(db)))
            }
            paramIndex += 1
        }

        if let targetSlug, !targetSlug.isEmpty {
            guard bindText(stmt, index: paramIndex, value: targetSlug) == SQLITE_OK else {
                throw LCDumpStoreError.sqliteError(String(cString: sqlite3_errmsg(db)))
            }
            paramIndex += 1
        }

        guard sqlite3_bind_int(stmt, paramIndex, Int32(limit)) == SQLITE_OK,
              sqlite3_bind_int(stmt, paramIndex + 1, Int32(offset)) == SQLITE_OK else {
            throw LCDumpStoreError.sqliteError(String(cString: sqlite3_errmsg(db)))
        }

        var hits: [LCDumpSearchHit] = []
        hits.reserveCapacity(min(limit, 64))

        while true {
            try Task.checkCancellation()
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_ROW {
                let rowId = sqlite3_column_int64(stmt, 0)
                let slug = columnString(stmt, index: 1) ?? ""
                let rawScope = columnString(stmt, index: 2) ?? LCDumpSearchScope.all.rawValue
                let hitScope = LCDumpSearchScope(rawValue: rawScope) ?? .all
                let title = columnString(stmt, index: 3) ?? ""
                let snippet = normalizeSubtitle(columnString(stmt, index: 4) ?? "")
                let relPath = columnString(stmt, index: 5).flatMap { $0.isEmpty ? nil : $0 }

                hits.append(LCDumpSearchHit(
                    id: "\(rowId):\(slug):\(hitScope.rawValue)",
                    targetSlug: slug,
                    scope: hitScope,
                    title: title,
                    subtitle: snippet.isEmpty ? hitScope.displayName : snippet,
                    relativeFilePath: relPath
                ))
            } else if stepRC == SQLITE_DONE {
                break
            } else {
                throw LCDumpStoreError.sqliteError(String(cString: sqlite3_errmsg(db)))
            }
        }

        return hits
    }

    // MARK: - Pruned Index Streaming Fallback

    private static func searchStreamingFallback(
        dumpDirectoryURL: URL,
        query: String,
        scope: LCDumpSearchScope,
        targetSlug: String?,
        limit: Int,
        offset: Int
    ) throws -> [LCDumpSearchHit] {
        let tokens = query
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return [] }

        let targetSlugs = resolveTargetSlugs(in: dumpDirectoryURL, requestedSlug: targetSlug)
        let decoder = LCDumpJSON.makeDecoder()

        var hits: [LCDumpSearchHit] = []
        hits.reserveCapacity(min(limit, 64))
        var matchedSoFar = 0

        func recordHit(
            slug: String,
            hitScope: LCDumpSearchScope,
            title: String,
            subtitle: String,
            relativePath: String?
        ) -> Bool {
            let currentMatchIndex = matchedSoFar
            matchedSoFar += 1
            if currentMatchIndex < offset {
                return false
            }
            hits.append(LCDumpSearchHit(
                id: "fallback:\(currentMatchIndex):\(slug):\(hitScope.rawValue)",
                targetSlug: slug,
                scope: hitScope,
                title: title,
                subtitle: normalizeSubtitle(subtitle),
                relativeFilePath: relativePath
            ))
            return hits.count >= limit
        }

        for slug in targetSlugs {
            try Task.checkCancellation()
            let targetDir = dumpDirectoryURL
                .appendingPathComponent("targets", isDirectory: true)
                .appendingPathComponent(slug, isDirectory: true)

            // 1. Objective-C metadata index
            if scope == .all || scope == .objc {
                let objcIndexURL = targetDir.appendingPathComponent("objc/_index.json")
                if let entries: [LCDumpStoredObjCIndexEntry] = decodeBoundedJSON(at: objcIndexURL, decoder: decoder) {
                    for entry in entries {
                        try Task.checkCancellation()
                        let haystack = "\(entry.name) \(entry.subtitle) \(entry.superclassName ?? "") \(entry.protocols.joined(separator: " ")) \(entry.sampleSelectors.joined(separator: " "))".lowercased()
                        if matchesAllTokens(tokens, in: haystack) {
                            let rel = entry.relativePath ?? "targets/\(slug)/objc/_index.json"
                            if recordHit(slug: slug, hitScope: .objc, title: entry.name, subtitle: entry.subtitle, relativePath: rel) {
                                return hits
                            }
                        }
                    }
                }
            }

            // 2. Swift metadata index
            if scope == .all || scope == .swift {
                let swiftIndexURL = targetDir.appendingPathComponent("swift/_index.json")
                if let entries: [LCDumpStoredSwiftIndexEntry] = decodeBoundedJSON(at: swiftIndexURL, decoder: decoder) {
                    for entry in entries {
                        try Task.checkCancellation()
                        let haystack = "\(entry.name) \(entry.kind) \(entry.subtitle) \(entry.conformances.joined(separator: " "))".lowercased()
                        if matchesAllTokens(tokens, in: haystack) {
                            let rel = entry.relativePath ?? "targets/\(slug)/swift/_index.json"
                            if recordHit(slug: slug, hitScope: .swift, title: entry.name, subtitle: entry.subtitle, relativePath: rel) {
                                return hits
                            }
                        }
                    }
                }
            }

            // 3. Entitlements (XML plist, decoded DER XML, and codesign summary)
            if scope == .all || scope == .entitlements {
                let codesignURL = targetDir.appendingPathComponent("macho/codesign.json")
                if let codesign: LCDumpStoredCodeSign = decodeBoundedJSON(at: codesignURL, decoder: decoder) {
                    let entRel: String
                    if codesign.hasXMLEntitlements {
                        entRel = "targets/\(slug)/macho/entitlements.plist"
                    } else if codesign.hasDEREntitlementsXML {
                        entRel = "targets/\(slug)/macho/der_entitlements.xml"
                    } else {
                        entRel = "targets/\(slug)/macho/codesign.json"
                    }

                    var matchedKeys = Set<String>()
                    for item in codesign.entitlements {
                        try Task.checkCancellation()
                        let haystack = "\(item.key) \(item.value)".lowercased()
                        if matchesAllTokens(tokens, in: haystack) {
                            matchedKeys.insert(item.key)
                            if recordHit(slug: slug, hitScope: .entitlements, title: item.key, subtitle: item.value, relativePath: entRel) {
                                return hits
                            }
                        }
                    }

                    if codesign.hasDEREntitlementsXML {
                        let derRel = "targets/\(slug)/macho/der_entitlements.xml"
                        let derURL = targetDir.appendingPathComponent("macho/der_entitlements.xml")
                        if FileManager.default.fileExists(atPath: derURL.path) {
                            var reachedLimit = false
                            try streamLines(at: derURL) { line in
                                let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !trimmedLine.isEmpty else { return true }
                                guard matchesAllTokens(tokens, in: trimmedLine.lowercased()) else { return true }
                                // Skip lines that simply repeat an already-reported entitlement key
                                if matchedKeys.contains(where: { trimmedLine.contains($0) }) {
                                    return true
                                }
                                if recordHit(
                                    slug: slug,
                                    hitScope: .entitlements,
                                    title: String(trimmedLine.prefix(180)),
                                    subtitle: "DER Entitlements XML",
                                    relativePath: derRel
                                ) {
                                    reachedLimit = true
                                    return false
                                }
                                return true
                            }
                            if reachedLimit { return hits }
                        }
                    }
                }
            }

            // 4. Linked dylibs
            if scope == .all || scope == .dylibs {
                let dylibsURL = targetDir.appendingPathComponent("macho/dylibs.json")
                if let doc: LCDumpStoredDylibsDocument = decodeBoundedJSON(at: dylibsURL, decoder: decoder) {
                    let dylibRel = "targets/\(slug)/macho/dylibs.json"
                    for dep in doc.dylibs {
                        try Task.checkCancellation()
                        let haystack = "\(dep.path) \(dep.kind) \(dep.currentVersion) \(dep.statusNote ?? "")".lowercased()
                        if matchesAllTokens(tokens, in: haystack) {
                            let title = (dep.path as NSString).lastPathComponent
                            let subtitle = "[\(dep.kind)] \(dep.path)"
                            if recordHit(slug: slug, hitScope: .dylibs, title: title, subtitle: subtitle, relativePath: dylibRel) {
                                return hits
                            }
                        }
                    }
                }
            }

            // 5. Symbols (streamed line-by-line)
            if scope == .all || scope == .symbols {
                let symbolFiles: [(url: URL, rel: String)] = [
                    (targetDir.appendingPathComponent("symbols/exports.jsonl"), "targets/\(slug)/symbols/exports.jsonl"),
                    (targetDir.appendingPathComponent("symbols/symtab.jsonl"), "targets/\(slug)/symbols/symtab.jsonl")
                ]
                for file in symbolFiles where FileManager.default.fileExists(atPath: file.url.path) {
                    var reachedLimit = false
                    try streamLines(at: file.url) { line in
                        guard !line.isEmpty else { return true }
                        let lower = line.lowercased()
                        guard matchesAllTokens(tokens, in: lower) else { return true }

                        if let data = line.data(using: .utf8),
                           let parsed = try? decoder.decode(LCDumpStoredSymbolLine.self, from: data) {
                            let subtitle = "\(parsed.scope) · \(parsed.address)"
                            if recordHit(slug: slug, hitScope: .symbols, title: parsed.demangledName, subtitle: subtitle, relativePath: file.rel) {
                                reachedLimit = true
                                return false
                            }
                        } else {
                            if recordHit(slug: slug, hitScope: .symbols, title: String(line.prefix(160)), subtitle: "Symbol", relativePath: file.rel) {
                                reachedLimit = true
                                return false
                            }
                        }
                        return true
                    }
                    if reachedLimit { return hits }
                }
            }

            // 6. Strings (streamed line-by-line across category files + all.jsonl if present)
            if scope == .all || scope == .strings {
                let plainStringFiles: [(name: String, label: String)] = [
                    ("urls.txt", "URL"),
                    ("schemes.txt", "URL Scheme"),
                    ("paths.txt", "Path"),
                    ("identifiers.txt", "Identifier")
                ]
                for entry in plainStringFiles {
                    let url = targetDir.appendingPathComponent("strings/\(entry.name)")
                    guard FileManager.default.fileExists(atPath: url.path) else { continue }
                    let rel = "targets/\(slug)/strings/\(entry.name)"
                    var reachedLimit = false
                    try streamLines(at: url) { line in
                        guard !line.isEmpty else { return true }
                        if matchesAllTokens(tokens, in: line.lowercased()) {
                            if recordHit(slug: slug, hitScope: .strings, title: String(line.prefix(200)), subtitle: entry.label, relativePath: rel) {
                                reachedLimit = true
                                return false
                            }
                        }
                        return true
                    }
                    if reachedLimit { return hits }
                }

                let allStringsURL = targetDir.appendingPathComponent("strings/all.jsonl")
                if FileManager.default.fileExists(atPath: allStringsURL.path) {
                    let rel = "targets/\(slug)/strings/all.jsonl"
                    var reachedLimit = false
                    try streamLines(at: allStringsURL) { line in
                        guard !line.isEmpty else { return true }
                        guard matchesAllTokens(tokens, in: line.lowercased()) else { return true }

                        if let data = line.data(using: .utf8),
                           let parsed = try? decoder.decode(LCDumpStoredStringLine.self, from: data) {
                            let subtitle = "\(parsed.category) · \(parsed.section) @ \(parsed.vmAddress)"
                            if recordHit(slug: slug, hitScope: .strings, title: String(parsed.value.prefix(200)), subtitle: subtitle, relativePath: rel) {
                                reachedLimit = true
                                return false
                            }
                        }
                        return true
                    }
                    if reachedLimit { return hits }
                }
            }
        }

        return hits
    }

    // MARK: - Helpers

    private static func resolveTargetSlugs(in dumpDir: URL, requestedSlug: String?) -> [String] {
        if let requestedSlug, !requestedSlug.isEmpty {
            return [requestedSlug]
        }

        let manifestURL = dumpDir.appendingPathComponent("manifest.json")
        if let manifest: LCDumpManifest = decodeBoundedJSON(at: manifestURL, decoder: LCDumpJSON.makeDecoder()) {
            let slugs = manifest.targets.map(\.slug)
            if !slugs.isEmpty {
                return slugs
            }
        }

        let targetsDir = dumpDir.appendingPathComponent("targets", isDirectory: true)
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: targetsDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return children
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map(\.lastPathComponent)
            .sorted()
    }

    private static func decodeBoundedJSON<T: Decodable>(
        at url: URL,
        decoder: JSONDecoder,
        maxBytes: Int64 = 16 * 1024 * 1024
    ) -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > maxBytes {
            return nil
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(T.self, from: data)
    }

    /// Streams UTF-8 lines from `url` in 64 KiB chunks without loading the whole file.
    /// Return `false` from `visitor` to stop scanning immediately.
    private static func streamLines(
        at url: URL,
        chunkSize: Int = 65_536,
        maxLineBytes: Int = 16_384,
        visitor: (String) -> Bool
    ) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var pending = Data()
        pending.reserveCapacity(4_096)
        let newline: UInt8 = 0x0A
        let carriageReturn: UInt8 = 0x0D

        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                break
            }

            var cursor = chunk.startIndex
            while cursor < chunk.endIndex {
                if let nlIdx = chunk[cursor...].firstIndex(of: newline) {
                    let segment = chunk[cursor..<nlIdx]
                    if pending.count < maxLineBytes {
                        let room = maxLineBytes - pending.count
                        pending.append(contentsOf: segment.prefix(room))
                    }
                    if pending.last == carriageReturn {
                        pending.removeLast()
                    }
                    let line = String(decoding: pending, as: UTF8.self)
                    pending.removeAll(keepingCapacity: true)
                    if !visitor(line) {
                        return
                    }
                    cursor = chunk.index(after: nlIdx)
                } else {
                    let remaining = chunk[cursor...]
                    if pending.count < maxLineBytes {
                        let room = maxLineBytes - pending.count
                        pending.append(contentsOf: remaining.prefix(room))
                    }
                    break
                }
            }
        }

        if !pending.isEmpty {
            if pending.last == carriageReturn {
                pending.removeLast()
            }
            let line = String(decoding: pending, as: UTF8.self)
            _ = visitor(line)
        }
    }

    private static func matchesAllTokens(_ tokens: [String], in lowercasedText: String) -> Bool {
        for token in tokens {
            if !lowercasedText.contains(token) {
                return false
            }
        }
        return true
    }

    private static func bindText(_ stmt: OpaquePointer, index: Int32, value: String) -> Int32 {
        let sanitized = value.replacingOccurrences(of: "\0", with: "")
        return sanitized.withCString { cStr in
            sqlite3_bind_text(stmt, index, cStr, -1, sqliteTransient)
        }
    }

    private static func columnString(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let raw = sqlite3_column_text(stmt, index) else {
            return nil
        }
        let byteCount = Int(sqlite3_column_bytes(stmt, index))
        guard byteCount > 0 else { return "" }
        let buffer = UnsafeBufferPointer(start: raw, count: byteCount)
        return String(decoding: buffer, as: UTF8.self)
    }

    private static func normalizeSubtitle(_ raw: String) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if collapsed.count <= 220 {
            return collapsed
        }
        return String(collapsed.prefix(220)) + "…"
    }
}
