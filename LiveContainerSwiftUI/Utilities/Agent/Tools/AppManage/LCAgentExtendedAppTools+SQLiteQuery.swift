//
//  LCAgentExtendedAppTools+SQLiteQuery.swift
//  LiveContainerSwiftUI
//
//  Strictly read-only SQLite table, row, and query inspection handlers
//  for `app_query_sqlite`.
//

import Foundation
import SQLite3

extension LCAgentExtendedAppTools {
    // MARK: - 3. app_query_sqlite

    @MainActor
    static func executeAppQuerySQLite(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        let relativePath = trimmedArg(args, "path")
        let scopeRaw = trimmedArg(args, "scope").lowercased()
        let scope = scopeRaw.isEmpty ? "data" : scopeRaw
        guard scope == "data" || scope == "bundle" else {
            return errorOutcome("Invalid scope '\(scope)'. Expected 'data' or 'bundle'.")
        }
        guard !relativePath.isEmpty else {
            return errorOutcome("app_query_sqlite requires 'path' relative to the selected \(scope) root.")
        }

        let model = DataManager.shared.model
        guard let app = resolveAppOrError(args: args, in: model) else {
            return appNotFoundOutcome(model: model, args: args)
        }
        do {
            try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        let rootURL: URL
        var stopAccess: (() -> Void)?
        if scope == "bundle" {
            guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
                return errorOutcome("Unable to locate app bundle path.")
            }
            rootURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
        } else {
            guard let container = resolveContainer(args: args, on: app) else {
                return containerNotFoundOutcome(app: app, query: trimmedArg(args, "container_folder_name"))
            }
            do {
                let (url, release) = try LCAgentLiveContainerTools.resolveAccessibleContainerURL(container)
                rootURL = url
                stopAccess = release
            } catch {
                return errorOutcome("Unable to access container '\(container.name)': \(error.localizedDescription)")
            }
        }
        defer { stopAccess?() }

        let table = trimmedArg(args, "table")
        let sql = args["sql"]?.stringValue ?? ""
        let limit = max(1, min(args["limit"]?.intValue ?? defaultSQLiteRows, maxSQLiteRows))
        let offset = max(0, args["offset"]?.intValue ?? 0)

        do {
            let output = try await lcRunOffMain {
                let dbURL = try Self.resolveSafeRelativePath(rootURL: rootURL, relativePath: relativePath)
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: dbURL.path, isDirectory: &isDir), !isDir.boolValue else {
                    throw "Database file not found at '\(relativePath)'."
                }
                switch action {
                case "tables":
                    return try Self.sqliteListTables(dbURL: dbURL, rootURL: rootURL, relativePath: relativePath)
                case "rows":
                    guard !table.isEmpty else {
                        throw "rows action requires 'table'."
                    }
                    return try Self.sqliteReadRows(dbURL: dbURL, table: table, limit: limit, offset: offset)
                case "query":
                    guard !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw "query action requires non-empty 'sql'."
                    }
                    return try Self.sqliteRunQuery(dbURL: dbURL, sql: sql, limit: limit)
                default:
                    throw "Unknown app_query_sqlite action '\(action)'."
                }
            }
            return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: output))
        } catch {
            return errorOutcome(error.localizedDescription)
        }
    }

    private static func sqliteListTables(dbURL: URL, rootURL: URL, relativePath: String) throws -> String {
        let tables = try LCFileExplorerService.loadSQLiteTables(at: dbURL, rootURL: rootURL, needsSecurityScope: false)
        var result = "Tables/views in \(relativePath) (\(tables.count)):\n"
        var truncated = false
        for item in tables {
            let countLabel = item.rowCount >= 0 ? "\(item.rowCount) rows" : "row count unavailable"
            let schema = item.createSQL.count > 2048 ? String(item.createSQL.prefix(2048)) + "…" : item.createSQL
            let entry = "- \(item.name) (\(countLabel))\n  \(schema.isEmpty ? "(no SQL)" : schema)\n"
            if result.utf8.count + entry.utf8.count > maxSQLiteOutputBytes {
                truncated = true
                break
            }
            result.append(entry)
        }
        if truncated {
            result.append("... [truncated at \(maxSQLiteOutputBytes / 1024) KB limit]\n")
        }
        return result
    }

    private static func sqliteReadRows(dbURL: URL, table: String, limit: Int, offset: Int) throws -> String {
        let db = try LCFileExplorerService.openSQLiteReadOnly(at: dbURL)
        defer { sqlite3_close(db) }

        let quoted = try LCFileExplorerService.quoteSQLiteIdentifier(table)
        var totalRows: Int64?
        var countStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \(quoted);", -1, &countStmt, nil) == SQLITE_OK, let countStmt {
            defer { sqlite3_finalize(countStmt) }
            if sqlite3_stmt_readonly(countStmt) != 0, sqlite3_step(countStmt) == SQLITE_ROW {
                totalRows = sqlite3_column_int64(countStmt, 0)
            }
        }
        let sql = "SELECT * FROM \(quoted) LIMIT \(limit) OFFSET \(offset);"
        return try sqliteExecutePreparedReadOnly(db: db, sql: sql, limit: limit, headerPrefix: "Table \(table) (offset=\(offset), limit=\(limit)\(totalRows.map { ", total=\($0)" } ?? ""))")
    }

    private static func sqliteRunQuery(dbURL: URL, sql: String, limit: Int) throws -> String {
        if isDisallowedReadOnlySQL(sql) {
            throw "Only read-only SQL statements are allowed."
        }
        let db = try LCFileExplorerService.openSQLiteReadOnly(at: dbURL)
        defer { sqlite3_close(db) }
        return try sqliteExecutePreparedReadOnly(db: db, sql: sql, limit: limit, headerPrefix: "Query result (limit=\(limit))")
    }

    private static func sqliteExecutePreparedReadOnly(
        db: OpaquePointer,
        sql: String,
        limit: Int,
        headerPrefix: String
    ) throws -> String {
        let prepared: OpaquePointer = try sql.withCString { cSql in
            var stmt: OpaquePointer?
            var tail: UnsafePointer<CChar>?
            let rc = sqlite3_prepare_v2(db, cSql, -1, &stmt, &tail)
            guard rc == SQLITE_OK else {
                if let stmt { sqlite3_finalize(stmt) }
                throw LCFileExplorerError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
            }
            if let tail {
                var ptr = tail
                while ptr.pointee != 0 {
                    let byte = UInt8(bitPattern: ptr.pointee)
                    if byte != UInt8(ascii: " ") && byte != UInt8(ascii: "\t") &&
                        byte != UInt8(ascii: "\n") && byte != UInt8(ascii: "\r") &&
                        byte != UInt8(ascii: ";") {
                        if let stmt { sqlite3_finalize(stmt) }
                        throw "Only a single SQL statement is allowed."
                    }
                    ptr = ptr.advanced(by: 1)
                }
            }
            guard let stmt else {
                throw "SQL query is empty."
            }
            return stmt
        }
        defer { sqlite3_finalize(prepared) }

        guard sqlite3_stmt_readonly(prepared) != 0 else {
            throw "Only read-only SQL statements are allowed."
        }

        let colCount = Int(sqlite3_column_count(prepared))
        var columns: [String] = []
        columns.reserveCapacity(colCount)
        for idx in 0..<colCount {
            let name = sqlite3_column_name(prepared, Int32(idx)).map { String(cString: $0) } ?? "col_\(idx)"
            columns.append(name)
        }

        var rowLines: [String] = []
        var usedBytes = headerPrefix.utf8.count + 256
        var hasMoreRows = false
        var truncatedByBytes = false

        while true {
            if Task.isCancelled {
                throw CancellationError()
            }
            let stepRC = sqlite3_step(prepared)
            if stepRC == SQLITE_DONE {
                break
            }
            guard stepRC == SQLITE_ROW else {
                throw LCFileExplorerError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
            }
            if rowLines.count >= limit {
                hasMoreRows = true
                break
            }
            var rowValues: [Any] = []
            rowValues.reserveCapacity(colCount)
            for idx in 0..<colCount {
                rowValues.append(readSQLiteCell(stmt: prepared, index: Int32(idx)))
            }
            let encodedLine: String
            if let lineData = try? JSONSerialization.data(withJSONObject: rowValues, options: []),
               let lineStr = String(data: lineData, encoding: .utf8) {
                encodedLine = lineStr
            } else {
                encodedLine = String(describing: rowValues)
            }
            if usedBytes + encodedLine.utf8.count + 1 > maxSQLiteOutputBytes {
                truncatedByBytes = true
                hasMoreRows = true
                break
            }
            rowLines.append(encodedLine)
            usedBytes += encodedLine.utf8.count + 1
        }

        let colsLine: String
        if let colData = try? JSONSerialization.data(withJSONObject: columns, options: []),
           let colStr = String(data: colData, encoding: .utf8) {
            colsLine = colStr
        } else {
            colsLine = String(describing: columns)
        }

        var out = "\(headerPrefix), returned=\(rowLines.count), has_more=\(hasMoreRows)\ncolumns: \(colsLine)\n"
        for line in rowLines {
            out.append(line)
            out.append("\n")
        }
        if truncatedByBytes {
            out.append("... [truncated at \(maxSQLiteOutputBytes / 1024) KB output limit]\n")
        }
        return out
    }

    private static func readSQLiteCell(stmt: OpaquePointer, index: Int32) -> Any {
        switch sqlite3_column_type(stmt, index) {
        case SQLITE_NULL:
            return NSNull()
        case SQLITE_INTEGER:
            return sqlite3_column_int64(stmt, index)
        case SQLITE_FLOAT:
            let val = sqlite3_column_double(stmt, index)
            return val.isFinite ? val : String(val)
        case SQLITE_TEXT:
            guard let ptr = sqlite3_column_text(stmt, index) else { return "" }
            let byteCount = Int(sqlite3_column_bytes(stmt, index))
            guard byteCount > 0 else { return "" }
            let readLen = min(byteCount, maxSQLiteCellChars * 4 + 4)
            let decoded = String(decoding: Data(bytes: ptr, count: readLen), as: UTF8.self)
            if decoded.count > maxSQLiteCellChars || byteCount > readLen {
                return String(decoded.prefix(maxSQLiteCellChars)) + "… [truncated, \(byteCount) bytes]"
            }
            return decoded
        case SQLITE_BLOB:
            let byteCount = Int(sqlite3_column_bytes(stmt, index))
            guard byteCount > 0, let ptr = sqlite3_column_blob(stmt, index) else {
                return "<BLOB 0 bytes>"
            }
            let prefixLen = min(byteCount, maxSQLiteBlobHexBytes)
            let bytes = UnsafeRawBufferPointer(start: ptr, count: prefixLen)
            let hex = bytes.map { String(format: "%02x", $0) }.joined()
            let suffix = byteCount > prefixLen ? "…" : ""
            return "<BLOB \(byteCount) bytes: \(hex)\(suffix)>"
        default:
            return ""
        }
    }

    private static let readOnlyPragmasNoArgs: Set<String> = [
        "table_list", "database_list", "user_version", "schema_version",
        "encoding", "journal_mode", "page_count", "page_size",
        "compile_options", "collation_list", "function_list", "module_list",
        "integrity_check", "quick_check", "query_only"
    ]

    private static let readOnlyPragmasWithArg: Set<String> = [
        "table_info", "table_xinfo", "table_list",
        "index_list", "index_info", "index_xinfo", "foreign_key_list"
    ]

    private static let allowedReadOnlyLeadingKeywords: Set<String> = [
        "select", "with", "values", "explain", "pragma"
    ]

    private static func isDisallowedReadOnlySQL(_ sql: String) -> Bool {
        var idx = sql.startIndex
        while idx < sql.endIndex {
            let ch = sql[idx]
            if ch.isWhitespace {
                idx = sql.index(after: idx)
            } else if sql[idx...].hasPrefix("--") {
                if let nl = sql[idx...].firstIndex(of: "\n") {
                    idx = sql.index(after: nl)
                } else {
                    return false
                }
            } else if sql[idx...].hasPrefix("/*") {
                let afterStart = sql.index(idx, offsetBy: 2)
                if let end = sql[afterStart...].range(of: "*/") {
                    idx = end.upperBound
                } else {
                    return false
                }
            } else {
                break
            }
        }
        let remainder = sql[idx...].lowercased()
        guard !remainder.isEmpty else { return false }
        let keyword = String(remainder.prefix(while: { $0.isLetter || $0 == "_" }))
        guard allowedReadOnlyLeadingKeywords.contains(keyword) else { return true }
        guard keyword == "pragma" else { return false }
        let afterPragma = remainder.dropFirst(6).drop(while: { $0.isWhitespace })
        if afterPragma.contains("=") { return true }
        let nameToken = afterPragma.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." })
        let pragmaName = String(nameToken.split(separator: ".").last ?? "")
        let trailing = afterPragma.dropFirst(nameToken.count).drop(while: { $0.isWhitespace })
        if trailing.hasPrefix("(") {
            return !readOnlyPragmasWithArg.contains(pragmaName)
        }
        return !readOnlyPragmasNoArgs.contains(pragmaName) && !readOnlyPragmasWithArg.contains(pragmaName)
    }
}
