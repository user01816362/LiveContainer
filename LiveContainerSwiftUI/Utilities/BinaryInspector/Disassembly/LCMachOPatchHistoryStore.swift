//
//  LCMachOPatchHistoryStore.swift
//  LiveContainerSwiftUI
//
//  Versioned JSON patch transaction history store (`.lc_patch_history/<uuid>/`)
//  stored alongside `.lc_patch_backup` so individual binary patch revisions can
//  be inspected and cleanly reverted without forcing an all-or-nothing stock reset.
//

import Foundation

/// A single byte-range patch recorded within a patch revision transaction.
struct LCMachOPatchHistoryEntry: Codable, Hashable, Sendable {
    let label: String?
    let vmaddr: UInt64?
    let sliceRelativeOffset: UInt64
    let fileOffset: UInt64
    let sectionName: String?
    let beforeHex: String
    let afterHex: String
    let asmSource: String?
    let beforeDisassembly: String?
    let afterDisassembly: String?

    init(
        label: String?,
        vmaddr: UInt64?,
        sliceRelativeOffset: UInt64,
        fileOffset: UInt64,
        sectionName: String?,
        beforeHex: String,
        afterHex: String,
        asmSource: String? = nil,
        beforeDisassembly: String? = nil,
        afterDisassembly: String? = nil
    ) {
        self.label = label
        self.vmaddr = vmaddr
        self.sliceRelativeOffset = sliceRelativeOffset
        self.fileOffset = fileOffset
        self.sectionName = sectionName
        self.beforeHex = beforeHex
        self.afterHex = afterHex
        self.asmSource = asmSource
        self.beforeDisassembly = beforeDisassembly
        self.afterDisassembly = afterDisassembly
    }
}

/// A persisted versioned patch transaction for a specific Mach-O binary.
struct LCMachOPatchRevision: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let timestamp: Date
    let timestampTag: String
    let binaryName: String
    let binaryUUID: String?
    let architectureName: String
    let label: String?
    let beforeSHA256: String
    let afterSHA256: String
    let entries: [LCMachOPatchHistoryEntry]
    let revertedAt: Date?
    let revertSHA256: String?

    var isReverted: Bool { revertedAt != nil }

    var fileName: String {
        "\(timestampTag)_\(id).json"
    }

    func markingReverted(at date: Date = Date(), afterRevertSHA256: String?) -> LCMachOPatchRevision {
        LCMachOPatchRevision(
            id: id,
            timestamp: timestamp,
            timestampTag: timestampTag,
            binaryName: binaryName,
            binaryUUID: binaryUUID,
            architectureName: architectureName,
            label: label,
            beforeSHA256: beforeSHA256,
            afterSHA256: afterSHA256,
            entries: entries,
            revertedAt: date,
            revertSHA256: afterRevertSHA256
        )
    }
}

/// Persistent `.lc_patch_history/<uuid>/<timestamp>_<id>.json` store located
/// alongside `.lc_patch_backup` in the target binary's parent directory.
enum LCMachOPatchHistoryStore {
    static let historyFolderName = ".lc_patch_history"

    /// Returns the history directory for a binary (`.lc_patch_history/<uuid-or-binary-name>/`).
    static func historyDirectory(for binaryURL: URL, uuid: String?) -> URL {
        let rootDir = binaryURL.deletingLastPathComponent()
            .appendingPathComponent(historyFolderName, isDirectory: true)
        let bucket = sanitizedBucketName(uuid: uuid, fallbackBinaryName: binaryURL.lastPathComponent)
        return rootDir.appendingPathComponent(bucket, isDirectory: true)
    }

    /// Atomically persists a new patch revision transaction and returns the stored model.
    @discardableResult
    static func recordRevision(
        for binaryURL: URL,
        uuid: String?,
        architectureName: String,
        beforeSHA256: String,
        afterSHA256: String,
        label: String?,
        entries: [LCMachOPatchHistoryEntry]
    ) throws -> LCMachOPatchRevision {
        let now = Date()
        let revID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).uppercased()
        let stamp = formatTimestampTag(now)

        let derivedLabel: String?
        if let label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            derivedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            let entryLabels = entries.compactMap(\.label).filter { !$0.isEmpty }
            derivedLabel = entryLabels.isEmpty ? nil : entryLabels.prefix(3).joined(separator: ", ")
        }

        let revision = LCMachOPatchRevision(
            id: revID,
            timestamp: now,
            timestampTag: stamp,
            binaryName: binaryURL.lastPathComponent,
            binaryUUID: uuid,
            architectureName: architectureName,
            label: derivedLabel,
            beforeSHA256: beforeSHA256,
            afterSHA256: afterSHA256,
            entries: entries,
            revertedAt: nil,
            revertSHA256: nil
        )

        try writeRevision(revision, for: binaryURL, uuid: uuid)
        return revision
    }

    /// Lists all recorded patch revisions for a binary, sorted newest-first.
    static func listRevisions(for binaryURL: URL, uuid: String? = nil) -> [LCMachOPatchRevision] {
        let fm = FileManager.default
        let candidateDirs = candidateHistoryDirectories(for: binaryURL, uuid: uuid)
        let decoder = makeDecoder()

        var revisions: [LCMachOPatchRevision] = []
        var seenIDs = Set<String>()

        for dir in candidateDirs {
            guard fm.fileExists(atPath: dir.path),
                  let files = try? fm.contentsOfDirectory(
                      at: dir,
                      includingPropertiesForKeys: [.isRegularFileKey],
                      options: [.skipsHiddenFiles]
                  ) else {
                continue
            }

            for fileURL in files where fileURL.pathExtension.lowercased() == "json" {
                guard let data = try? Data(contentsOf: fileURL),
                      let rev = try? decoder.decode(LCMachOPatchRevision.self, from: data),
                      seenIDs.insert(rev.id).inserted else {
                    continue
                }
                revisions.append(rev)
            }
        }

        return revisions.sorted { lhs, rhs in
            if lhs.timestamp != rhs.timestamp {
                return lhs.timestamp > rhs.timestamp
            }
            return lhs.fileName > rhs.fileName
        }
    }

    /// Finds a specific revision by exact ID (case-insensitive) or unique prefix.
    static func findRevision(
        id: String,
        for binaryURL: URL,
        uuid: String? = nil
    ) -> LCMachOPatchRevision? {
        let query = id.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !query.isEmpty else { return nil }
        let all = listRevisions(for: binaryURL, uuid: uuid)
        if let exact = all.first(where: { $0.id.uppercased() == query }) {
            return exact
        }
        let prefixMatches = all.filter { $0.id.uppercased().hasPrefix(query) }
        return prefixMatches.count == 1 ? prefixMatches[0] : nil
    }

    /// Marks an existing revision as reverted (preserving audit history on disk).
    static func markRevisionReverted(
        _ revision: LCMachOPatchRevision,
        for binaryURL: URL,
        uuid: String? = nil,
        afterRevertSHA256: String? = nil
    ) throws {
        let updated = revision.markingReverted(at: Date(), afterRevertSHA256: afterRevertSHA256)
        try writeRevision(updated, for: binaryURL, uuid: uuid ?? revision.binaryUUID)
    }

    /// Marks all active revisions as reverted (e.g., after a full stock backup restore).
    static func markAllActiveRevisionsReverted(
        for binaryURL: URL,
        uuid: String? = nil,
        afterRestoreSHA256: String? = nil
    ) {
        let active = listRevisions(for: binaryURL, uuid: uuid).filter { !$0.isReverted }
        for rev in active {
            try? markRevisionReverted(rev, for: binaryURL, uuid: uuid ?? rev.binaryUUID, afterRevertSHA256: afterRestoreSHA256)
        }
    }

    // MARK: - Internal Persistence Helpers

    private static func writeRevision(
        _ revision: LCMachOPatchRevision,
        for binaryURL: URL,
        uuid: String?
    ) throws {
        let fm = FileManager.default
        let dir = historyDirectory(for: binaryURL, uuid: uuid)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let targetURL = dir.appendingPathComponent(revision.fileName)
        let encoder = makeEncoder()
        let data = try encoder.encode(revision)
        try data.write(to: targetURL, options: .atomic)
    }

    private static func candidateHistoryDirectories(for binaryURL: URL, uuid: String?) -> [URL] {
        var dirs: [URL] = []
        var seen = Set<String>()

        func appendUnique(_ url: URL) {
            let key = url.standardizedFileURL.path
            if seen.insert(key).inserted {
                dirs.append(url)
            }
        }

        if let uuid, !uuid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            appendUnique(historyDirectory(for: binaryURL, uuid: uuid))
        }
        appendUnique(historyDirectory(for: binaryURL, uuid: nil))
        return dirs
    }

    private static func sanitizedBucketName(uuid: String?, fallbackBinaryName: String) -> String {
        let raw: String
        if let uuid, !uuid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            raw = uuid.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        } else {
            raw = fallbackBinaryName
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = String(raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return cleaned.isEmpty ? "unknown_binary" : cleaned
    }

    private static func formatTimestampTag(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .iso8601)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.string(from: date)
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
