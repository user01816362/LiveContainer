//
//  LCDumpModels.swift
//  LiveContainerSwiftUI
//
//  Codable, Sendable models for LiveContainer's on-device Binary Inspector
//  dump store, manifests, search results, header listings, and structural diffs.
//

import Foundation

// MARK: - Dump Profiles & Errors

enum LCDumpProfile: String, CaseIterable, Identifiable, Codable, Sendable {
    case quickTriage = "quick_triage"
    case standard = "standard"
    case fullBundle = "full_bundle"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .quickTriage:
            return "Quick Triage"
        case .standard:
            return "Standard RE Dump"
        case .fullBundle:
            return "Full Bundle Dump"
        }
    }

    var subtitle: String {
        switch self {
        case .quickTriage:
            return "Overview, entitlements, dylibs & metadata indexes (~2s)"
        case .standard:
            return "Main binary headers (// IMP), Swift, symbols & strings"
        case .fullBundle:
            return "Main executable + all embedded frameworks, plugins & dylibs"
        }
    }
}

enum LCDumpStoreError: LocalizedError, Sendable {
    case dumpAlreadyInProgress
    case invalidDumpId(String)
    case dumpNotFound(String)
    case noInspectableTargets(String)
    case invalidRelativePath(String)
    case fileNotFound(String)
    case sqliteError(String)
    case exportFailed(String)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .dumpAlreadyInProgress:
            return "Another binary dump is already in progress."
        case let .invalidDumpId(id):
            return "Invalid dump identifier: '\(id)'."
        case let .dumpNotFound(id):
            return "Dump '\(id)' could not be found."
        case let .noInspectableTargets(name):
            return "No inspectable Mach-O binaries were found in '\(name)'."
        case let .invalidRelativePath(path):
            return "Blocked invalid or unsafe relative path: '\(path)'."
        case let .fileNotFound(path):
            return "File not found inside dump: '\(path)'."
        case let .sqliteError(reason):
            return "Search index error: \(reason)"
        case let .exportFailed(reason):
            return "Failed to export dump archive: \(reason)"
        case let .ioFailed(reason):
            return "Dump storage I/O error: \(reason)"
        }
    }
}

// MARK: - Public Dump Manifest & Index Models

struct LCDumpStorageStats: Codable, Sendable, Equatable {
    let totalBytes: Int64
    let prunableCacheBytes: Int64
    let fileCount: Int

    static let zero = LCDumpStorageStats(totalBytes: 0, prunableCacheBytes: 0, fileCount: 0)
}

struct LCDumpTargetCounts: Codable, Sendable, Equatable {
    let objcClasses: Int
    let objcProtocols: Int
    let objcCategories: Int
    let swiftTypes: Int
    let swiftConformances: Int
    let swiftAssociatedTypes: Int
    let functionStarts: Int
    let exports: Int
    let symtab: Int
    let strings: Int

    static let zero = LCDumpTargetCounts(
        objcClasses: 0,
        objcProtocols: 0,
        objcCategories: 0,
        swiftTypes: 0,
        swiftConformances: 0,
        swiftAssociatedTypes: 0,
        functionStarts: 0,
        exports: 0,
        symtab: 0,
        strings: 0
    )
}

struct LCDumpTargetManifest: Identifiable, Codable, Sendable, Equatable {
    var id: String { slug }
    let slug: String
    let kind: String
    let displayName: String
    let relativeBinaryPath: String
    let architecture: String
    let availableSlices: [String]
    let uuid: String?
    let binarySizeBytes: UInt64
    let isEncrypted: Bool
    let minOS: String?
    let sdk: String?
    let counts: LCDumpTargetCounts
    let hasObjCHeaders: Bool
    let hasSwiftFiles: Bool
}

struct LCDumpManifest: Identifiable, Codable, Sendable, Equatable {
    static let currentSchemaVersion = 1

    var id: String { dumpId }
    let schemaVersion: Int
    let dumpId: String
    let createdAt: Date
    let updatedAt: Date
    let profile: LCDumpProfile
    let displayName: String
    let bundleIdentifier: String
    let version: String
    let build: String
    let sourceRelativePath: String
    let storage: LCDumpStorageStats
    let targetCount: Int
    let encryptedTargets: Int
    let compatibilityIssues: Int
    let compatibilityWarnings: Int
    let totalObjCClasses: Int
    let totalObjCProtocols: Int
    let totalObjCCategories: Int
    let totalSwiftTypes: Int
    let totalSymbols: Int
    let totalStrings: Int
    let highlightEntitlements: [String]
    let targets: [LCDumpTargetManifest]
    let notes: [String]

    func makeIndexEntry() -> LCDumpIndexEntry {
        LCDumpIndexEntry(
            dumpId: dumpId,
            displayName: displayName,
            bundleIdentifier: bundleIdentifier,
            version: version,
            build: build,
            architecture: targets.first?.architecture ?? "unknown",
            profile: profile,
            createdAt: createdAt,
            updatedAt: updatedAt,
            totalBytes: storage.totalBytes,
            prunableCacheBytes: storage.prunableCacheBytes,
            targetCount: targetCount,
            totalObjCClasses: totalObjCClasses,
            totalSwiftTypes: totalSwiftTypes,
            totalSymbols: totalSymbols,
            encryptedTargets: encryptedTargets,
            compatibilityIssues: compatibilityIssues
        )
    }

    func updating(
        updatedAt: Date? = nil,
        storage: LCDumpStorageStats? = nil,
        notes: [String]? = nil
    ) -> LCDumpManifest {
        LCDumpManifest(
            schemaVersion: schemaVersion,
            dumpId: dumpId,
            createdAt: createdAt,
            updatedAt: updatedAt ?? self.updatedAt,
            profile: profile,
            displayName: displayName,
            bundleIdentifier: bundleIdentifier,
            version: version,
            build: build,
            sourceRelativePath: sourceRelativePath,
            storage: storage ?? self.storage,
            targetCount: targetCount,
            encryptedTargets: encryptedTargets,
            compatibilityIssues: compatibilityIssues,
            compatibilityWarnings: compatibilityWarnings,
            totalObjCClasses: totalObjCClasses,
            totalObjCProtocols: totalObjCProtocols,
            totalObjCCategories: totalObjCCategories,
            totalSwiftTypes: totalSwiftTypes,
            totalSymbols: totalSymbols,
            totalStrings: totalStrings,
            highlightEntitlements: highlightEntitlements,
            targets: targets,
            notes: notes ?? self.notes
        )
    }
}

struct LCDumpIndexEntry: Identifiable, Codable, Sendable, Equatable {
    var id: String { dumpId }
    let dumpId: String
    let displayName: String
    let bundleIdentifier: String
    let version: String
    let build: String
    let architecture: String
    let profile: LCDumpProfile
    let createdAt: Date
    let updatedAt: Date
    let totalBytes: Int64
    let prunableCacheBytes: Int64
    let targetCount: Int
    let totalObjCClasses: Int
    let totalSwiftTypes: Int
    let totalSymbols: Int
    let encryptedTargets: Int
    let compatibilityIssues: Int
}

struct LCDumpProgress: Sendable, Equatable {
    let phase: String
    let completedTargets: Int
    let totalTargets: Int
    let currentTargetName: String
    let fraction: Double
}

// MARK: - Search, Header Listing & Diff Models

enum LCDumpSearchScope: String, CaseIterable, Identifiable, Codable, Sendable {
    case all
    case objc
    case swift
    case symbols
    case strings
    case entitlements
    case dylibs

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .all: return "All"
        case .objc: return "ObjC"
        case .swift: return "Swift"
        case .symbols: return "Symbols"
        case .strings: return "Strings"
        case .entitlements: return "Entitlements"
        case .dylibs: return "Dylibs"
        }
    }
}

struct LCDumpSearchHit: Identifiable, Codable, Sendable, Equatable {
    let id: String
    let targetSlug: String
    let scope: LCDumpSearchScope
    let title: String
    let subtitle: String
    let relativeFilePath: String?
}

struct LCDumpHeaderListItem: Identifiable, Codable, Sendable, Equatable {
    var id: String { relativePath }
    let name: String
    let subtitle: String
    let kind: String
    let vmAddress: String?
    let relativePath: String
}

struct LCDumpClassMethodDiff: Identifiable, Codable, Sendable, Equatable {
    var id: String { className }
    let className: String
    let addedMethods: [String]
    let removedMethods: [String]
}

struct LCDumpDiffSummary: Identifiable, Codable, Sendable, Equatable {
    var id: String { "\(oldDumpId)__vs__\(newDumpId)" }
    let oldDumpId: String
    let newDumpId: String
    let createdAt: Date
    let addedObjCClasses: [String]
    let removedObjCClasses: [String]
    let addedSwiftTypes: [String]
    let removedSwiftTypes: [String]
    let addedEntitlements: [String]
    let removedEntitlements: [String]
    let addedDylibs: [String]
    let removedDylibs: [String]
    let markdownReport: String
    let modifiedObjCClasses: [LCDumpClassMethodDiff]?
    let addedSymbols: [String]?
    let removedSymbols: [String]?
    let addedStrings: [String]?
    let removedStrings: [String]?
    let infoPlistChanges: [String]?
    let segmentSizeDeltas: [String]?

    init(
        oldDumpId: String,
        newDumpId: String,
        createdAt: Date,
        addedObjCClasses: [String],
        removedObjCClasses: [String],
        addedSwiftTypes: [String],
        removedSwiftTypes: [String],
        addedEntitlements: [String],
        removedEntitlements: [String],
        addedDylibs: [String],
        removedDylibs: [String],
        markdownReport: String,
        modifiedObjCClasses: [LCDumpClassMethodDiff]? = nil,
        addedSymbols: [String]? = nil,
        removedSymbols: [String]? = nil,
        addedStrings: [String]? = nil,
        removedStrings: [String]? = nil,
        infoPlistChanges: [String]? = nil,
        segmentSizeDeltas: [String]? = nil
    ) {
        self.oldDumpId = oldDumpId
        self.newDumpId = newDumpId
        self.createdAt = createdAt
        self.addedObjCClasses = addedObjCClasses
        self.removedObjCClasses = removedObjCClasses
        self.addedSwiftTypes = addedSwiftTypes
        self.removedSwiftTypes = removedSwiftTypes
        self.addedEntitlements = addedEntitlements
        self.removedEntitlements = removedEntitlements
        self.addedDylibs = addedDylibs
        self.removedDylibs = removedDylibs
        self.markdownReport = markdownReport
        self.modifiedObjCClasses = modifiedObjCClasses
        self.addedSymbols = addedSymbols
        self.removedSymbols = removedSymbols
        self.addedStrings = addedStrings
        self.removedStrings = removedStrings
        self.infoPlistChanges = infoPlistChanges
        self.segmentSizeDeltas = segmentSizeDeltas
    }

    private enum CodingKeys: String, CodingKey {
        case oldDumpId, newDumpId, createdAt
        case addedObjCClasses, removedObjCClasses
        case addedSwiftTypes, removedSwiftTypes
        case addedEntitlements, removedEntitlements
        case addedDylibs, removedDylibs
        case markdownReport
        case modifiedObjCClasses
        case addedSymbols, removedSymbols
        case addedStrings, removedStrings
        case infoPlistChanges, segmentSizeDeltas
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.oldDumpId = try container.decode(String.self, forKey: .oldDumpId)
        self.newDumpId = try container.decode(String.self, forKey: .newDumpId)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.addedObjCClasses = try container.decode([String].self, forKey: .addedObjCClasses)
        self.removedObjCClasses = try container.decode([String].self, forKey: .removedObjCClasses)
        self.addedSwiftTypes = try container.decode([String].self, forKey: .addedSwiftTypes)
        self.removedSwiftTypes = try container.decode([String].self, forKey: .removedSwiftTypes)
        self.addedEntitlements = try container.decode([String].self, forKey: .addedEntitlements)
        self.removedEntitlements = try container.decode([String].self, forKey: .removedEntitlements)
        self.addedDylibs = try container.decode([String].self, forKey: .addedDylibs)
        self.removedDylibs = try container.decode([String].self, forKey: .removedDylibs)
        self.markdownReport = try container.decode(String.self, forKey: .markdownReport)
        self.modifiedObjCClasses = try container.decodeIfPresent([LCDumpClassMethodDiff].self, forKey: .modifiedObjCClasses)
        self.addedSymbols = try container.decodeIfPresent([String].self, forKey: .addedSymbols)
        self.removedSymbols = try container.decodeIfPresent([String].self, forKey: .removedSymbols)
        self.addedStrings = try container.decodeIfPresent([String].self, forKey: .addedStrings)
        self.removedStrings = try container.decodeIfPresent([String].self, forKey: .removedStrings)
        self.infoPlistChanges = try container.decodeIfPresent([String].self, forKey: .infoPlistChanges)
        self.segmentSizeDeltas = try container.decodeIfPresent([String].self, forKey: .segmentSizeDeltas)
    }
}

// MARK: - Internal On-Disk Artifact Schemas

enum LCDumpJSON {
    static func now() -> Date {
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let formatted = Date().formatted(style)
        return (try? Date(formatted, strategy: style)) ?? Date()
    }

    static func makePrettyEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return encoder
    }

    static func makeCompactEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let str = try container.decode(String.self)
            if let date = try? Date(str, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
                return date
            }
            if let date = try? Date(str, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: false)) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 date string: \(str)"
            )
        }
        return decoder
    }
}

struct LCDumpIndexFile: Codable, Sendable {
    let schemaVersion: Int
    let updatedAt: Date
    let entries: [LCDumpIndexEntry]
}

struct LCDumpStoredBundleInfo: Codable, Sendable {
    let displayName: String
    let bundleIdentifier: String
    let version: String
    let build: String
    let executableName: String?
    let minimumOSVersion: String?
    let sourceRelativePath: String
    let isBundleDirectory: Bool
    let hasInfoPlist: Bool
    let hasMobileProvision: Bool
    let urlSchemes: [String]
}

struct LCDumpStoredHeader: Codable, Sendable {
    let magic: String
    let cpuType: UInt32
    let cpuSubtype: UInt32
    let architectureName: String
    let availableSlices: [String]
    let fileType: UInt32
    let fileTypeName: String
    let numberOfCommands: UInt32
    let sizeOfCommands: UInt32
    let flags: UInt32
    let flagNames: [String]
    let is64Bit: Bool
    let isPIE: Bool
    let isEncrypted: Bool
    let cryptID: UInt32
    let uuid: String?
    let platformName: String?
    let minOSVersion: String?
    let sdkVersion: String?
    let sourceVersion: String?
    let entryPointOffset: String?
    let hasChainedFixups: Bool
    let hasExportsTrie: Bool
    let hasCodeSignature: Bool
    let hasObjCMetadata: Bool
    let hasSwiftMetadata: Bool
    let usesARC: Bool
    let hasStackCanary: Bool
    let isRestricted: Bool
    let hasDisabledModuleLoaderMarker: Bool
}

struct LCDumpStoredSection: Codable, Sendable {
    let sectionName: String
    let segmentName: String
    let vmAddress: String
    let size: UInt64
    let fileOffset: UInt64
    let flags: UInt32
}

struct LCDumpStoredSegment: Codable, Sendable {
    let name: String
    let vmAddress: String
    let vmSize: UInt64
    let fileOffset: UInt64
    let fileSize: UInt64
    let maxProtection: UInt32
    let initProtection: UInt32
    let protection: String
    let sections: [LCDumpStoredSection]
}

struct LCDumpStoredLoadCommand: Codable, Sendable {
    let index: Int
    let cmd: UInt32
    let name: String
    let cmdSize: UInt32
    let fileOffset: UInt64
    let summary: String
}

struct LCDumpStoredDylib: Codable, Sendable {
    let index: Int
    let path: String
    let kind: String
    let currentVersion: String
    let compatibilityVersion: String
    let statusNote: String?
    let isPotentiallyBroken: Bool
}

struct LCDumpStoredDylibsDocument: Codable, Sendable {
    let dylibs: [LCDumpStoredDylib]
    let rpaths: [String]
}

struct LCDumpStoredEntitlement: Codable, Sendable {
    let key: String
    let value: String
}

struct LCDumpStoredCodeSign: Codable, Sendable {
    let isSigned: Bool
    let isAdHoc: Bool
    let identifier: String?
    let teamIdentifier: String?
    let cdHashHex: String?
    let hashTypeName: String?
    let flags: UInt32
    let flagNames: [String]
    let hasXMLEntitlements: Bool
    let hasDEREntitlements: Bool
    let derEntitlementsSize: Int
    let hasDEREntitlementsXML: Bool
    let hasCMSSignature: Bool
    let cmsSignatureSize: Int
    let kernelSignatureValid: Bool?
    let entitlements: [LCDumpStoredEntitlement]
}

struct LCDumpStoredCompatibilityFinding: Codable, Sendable {
    let id: String
    let severity: String
    let title: String
    let detail: String
}

struct LCDumpStoredCompatibilityDocument: Codable, Sendable {
    let findings: [LCDumpStoredCompatibilityFinding]
    let diagnostics: [String]
}

struct LCDumpStoredTargetOverview: Codable, Sendable {
    let target: LCDumpTargetManifest
    let header: LCDumpStoredHeader
    let codeSign: LCDumpStoredCodeSign
    let compatibilityFindings: [LCDumpStoredCompatibilityFinding]
    let diagnostics: [String]
}

struct LCDumpStoredObjCIndexEntry: Codable, Sendable {
    let name: String
    let kind: String
    let subtitle: String
    let superclassName: String?
    let className: String?
    let vmAddress: String
    let protocols: [String]
    let propertyCount: Int
    let methodCount: Int
    let sampleSelectors: [String]
    let relativePath: String?
}

struct LCDumpStoredSwiftIndexEntry: Codable, Sendable {
    let name: String
    let kind: String
    let subtitle: String
    let vmAddress: String
    let fieldCount: Int
    let conformances: [String]
    let relativePath: String?
}

struct LCDumpStoredFunctionStartLine: Codable, Sendable {
    let startAddress: String
    let endAddress: String?
    let size: UInt64?
}

struct LCDumpStoredSwiftConformanceLine: Codable, Sendable {
    let typeName: String
    let protocolName: String
    let vmAddress: String
}

struct LCDumpStoredSwiftAssociatedTypeLine: Codable, Sendable {
    let conformingTypeName: String
    let protocolName: String
    let mappings: [String: String]
    let vmAddress: String
}

struct LCDumpStoredSymbolLine: Codable, Sendable {
    let rawName: String
    let demangledName: String
    let address: String
    let scope: String
    let isSwift: Bool
    let isObjC: Bool
}

struct LCDumpStoredStringLine: Codable, Sendable {
    let value: String
    let category: String
    let section: String
    let vmAddress: String
    let fileOffset: UInt64
}
