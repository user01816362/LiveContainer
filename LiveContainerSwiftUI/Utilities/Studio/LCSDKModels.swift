//
//  LCSDKModels.swift
//  LiveContainerSwiftUI
//
//  Data models for LiveContainer Studio's Multi-SDK Manager, build settings,
//  legal SDK catalog, zero-Apple-bytes range index manifest, and error types.
//

import Foundation

// MARK: - Studio Target & Toolchain Backend Kinds

enum LCStudioTargetType: String, CaseIterable, Identifiable, Codable, Sendable {
    case app = "app"
    case moduleDylib = "module_dylib"
    case framework = "framework"
    case swiftTests = "swift_tests"
    case python = "python"
    case webApp = "web_app"

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        switch raw {
        case "app":
            self = .app
        case "module_dylib", "tweak_dylib":
            self = .moduleDylib
        case "framework":
            self = .framework
        case "swift_tests":
            self = .swiftTests
        case "python":
            self = .python
        case "web_app", "webapp":
            self = .webApp
        default:
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unknown LCStudioTargetType value: \(raw)"
            )
        }
    }

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .app:
            return "iOS App (.app / .ipa)"
        case .moduleDylib:
            return "LiveContainer Module (.dylib)"
        case .framework:
            return "Dynamic Framework (.framework)"
        case .swiftTests:
            return "Swift Tests"
        case .python:
            return "Python App (.venv)"
        case .webApp:
            return "Web / Node.js App"
        }
    }

    var systemImage: String {
        switch self {
        case .app:
            return "app.badge.checkmark"
        case .moduleDylib:
            return "wrench.and.screwdriver"
        case .framework:
            return "shippingbox.fill"
        case .swiftTests:
            return "checkmark.diamond"
        case .python:
            return "terminal.fill"
        case .webApp:
            return "globe"
        }
    }

    var isLinuxRuntimeTarget: Bool {
        self == .python || self == .webApp
    }

    var requiresIOSSDK: Bool {
        !isLinuxRuntimeTarget
    }
}

enum LCStudioToolchainBackendKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "auto"
    case onDevice = "on_device"
    case remoteBuilder = "remote_builder"
    case custom = "custom"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto:
            return "Automatic (On-Device → Remote)"
        case .onDevice:
            return "On-Device Toolchain"
        case .remoteBuilder:
            return "Remote Mac Xcode Builder"
        case .custom:
            return "Custom Toolchain URL"
        }
    }

    var systemImage: String {
        switch self {
        case .auto:
            return "sparkles"
        case .onDevice:
            return "iphone.gen3"
        case .remoteBuilder:
            return "desktopcomputer"
        case .custom:
            return "link.circle"
        }
    }
}

enum LCStudioOptimizationLevel: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case debug = "debug"
    case release = "release"
    case size = "size"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .debug:
            return "Debug (-Onone)"
        case .release:
            return "Release (-O)"
        case .size:
            return "Size (-Osize / -Oz)"
        }
    }

    var swiftFlag: String {
        switch self {
        case .debug:
            return "-Onone"
        case .release:
            return "-O"
        case .size:
            return "-Osize"
        }
    }

    var clangFlag: String {
        switch self {
        case .debug:
            return "-O0"
        case .release:
            return "-O2"
        case .size:
            return "-Oz"
        }
    }

    var isOptimized: Bool {
        self != .debug
    }

    static func from(_ rawValue: String) -> LCStudioOptimizationLevel {
        switch rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "release", "speed", "-o", "o":
            return .release
        case "size", "osize", "-osize", "-oz", "oz":
            return .size
        default:
            return .debug
        }
    }
}

// MARK: - Project Build Settings

struct LCStudioBuildSettings: Codable, Equatable, Sendable {
    var sdkVersion: String = "27.2"
    var minimumIOSVersion: String = "17.0"
    var swiftLanguageVersion: String = "6"
    var strictConcurrency: String = "complete"
    var optimizationLevel: String = "debug"
    var customCompilationConditions: [String] = []
    var extraLinkerFlags: [String] = []
    var targetType: LCStudioTargetType = .app
    var buildNumber: Int = 1
    var marketingVersion: String = "1.0"
    var usageDescriptions: [String: String] = [:]
    var remoteBuilderURL: String = ""
    /// Legacy in-memory / migration-only field; `encode(to:)` always writes `""` so plaintext tokens never persist on disk.
    var remoteBuilderToken: String = ""
    var remoteBuilderAuthMode: LCAgentAuthMode = .bearer
    var remoteBuilderAuthHeaderName: String = "X-API-Key"
    var preferredBackend: LCStudioToolchainBackendKind = .auto
    var linkedFrameworks: [String] = []
    var swiftFlags: [String] = []
    var cFlags: [String] = []
    var bridgingHeaderPath: String? = nil
    var infoPlistEntries: [String: LCJSONValue] = [:]
    var entitlements: [String: LCJSONValue] = [:]
    var maxCompileJobs: Int = 0
    var lowMemoryMode: Bool = false
    var linuxContainerId: String? = nil
    var linuxEntryCommand: String? = nil
    var linuxDevPort: Int? = nil

    var resolvedOptimizationLevel: LCStudioOptimizationLevel {
        get { LCStudioOptimizationLevel.from(optimizationLevel) }
        set { optimizationLevel = newValue.rawValue }
    }

    init(
        sdkVersion: String = "27.2",
        minimumIOSVersion: String = "17.0",
        swiftLanguageVersion: String = "6",
        strictConcurrency: String = "complete",
        optimizationLevel: String = "debug",
        customCompilationConditions: [String] = [],
        extraLinkerFlags: [String] = [],
        targetType: LCStudioTargetType = .app,
        buildNumber: Int = 1,
        marketingVersion: String = "1.0",
        usageDescriptions: [String: String] = [:],
        remoteBuilderURL: String = "",
        remoteBuilderToken: String = "",
        preferredBackend: LCStudioToolchainBackendKind = .auto,
        remoteBuilderAuthMode: LCAgentAuthMode = .bearer,
        remoteBuilderAuthHeaderName: String = "X-API-Key",
        linkedFrameworks: [String] = [],
        swiftFlags: [String] = [],
        cFlags: [String] = [],
        bridgingHeaderPath: String? = nil,
        infoPlistEntries: [String: LCJSONValue] = [:],
        entitlements: [String: LCJSONValue] = [:],
        maxCompileJobs: Int = 0,
        lowMemoryMode: Bool = false,
        linuxContainerId: String? = nil,
        linuxEntryCommand: String? = nil,
        linuxDevPort: Int? = nil
    ) {
        self.sdkVersion = sdkVersion
        self.minimumIOSVersion = minimumIOSVersion
        self.swiftLanguageVersion = swiftLanguageVersion
        self.strictConcurrency = strictConcurrency
        self.optimizationLevel = optimizationLevel
        self.customCompilationConditions = customCompilationConditions
        self.extraLinkerFlags = extraLinkerFlags
        self.targetType = targetType
        self.buildNumber = buildNumber
        self.marketingVersion = marketingVersion
        self.usageDescriptions = usageDescriptions
        self.remoteBuilderURL = remoteBuilderURL
        self.remoteBuilderToken = remoteBuilderToken
        self.remoteBuilderAuthMode = remoteBuilderAuthMode
        self.remoteBuilderAuthHeaderName = remoteBuilderAuthHeaderName
        self.preferredBackend = preferredBackend
        self.linkedFrameworks = linkedFrameworks
        self.swiftFlags = swiftFlags
        self.cFlags = cFlags
        self.bridgingHeaderPath = bridgingHeaderPath
        self.infoPlistEntries = infoPlistEntries
        self.entitlements = entitlements
        self.maxCompileJobs = maxCompileJobs
        self.lowMemoryMode = lowMemoryMode
        self.linuxContainerId = linuxContainerId
        self.linuxEntryCommand = linuxEntryCommand
        self.linuxDevPort = linuxDevPort
    }

    enum CodingKeys: String, CodingKey {
        case sdkVersion
        case minimumIOSVersion
        case swiftLanguageVersion
        case strictConcurrency
        case optimizationLevel
        case customCompilationConditions
        case extraLinkerFlags
        case targetType
        case buildNumber
        case marketingVersion
        case usageDescriptions
        case remoteBuilderURL
        case remoteBuilderToken
        case remoteBuilderAuthMode
        case remoteBuilderAuthHeaderName
        case preferredBackend
        case linkedFrameworks
        case swiftFlags
        case cFlags
        case bridgingHeaderPath
        case infoPlistEntries
        case entitlements
        case maxCompileJobs
        case lowMemoryMode
        case linuxContainerId
        case linuxEntryCommand
        case linuxDevPort
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sdkVersion = try container.decodeIfPresent(String.self, forKey: .sdkVersion) ?? "27.2"
        self.minimumIOSVersion = try container.decodeIfPresent(String.self, forKey: .minimumIOSVersion) ?? "17.0"
        self.swiftLanguageVersion = try container.decodeIfPresent(String.self, forKey: .swiftLanguageVersion) ?? "6"
        self.strictConcurrency = try container.decodeIfPresent(String.self, forKey: .strictConcurrency) ?? "complete"
        self.optimizationLevel = try container.decodeIfPresent(String.self, forKey: .optimizationLevel) ?? "debug"
        self.customCompilationConditions = try container.decodeIfPresent([String].self, forKey: .customCompilationConditions) ?? []
        self.extraLinkerFlags = try container.decodeIfPresent([String].self, forKey: .extraLinkerFlags) ?? []
        self.targetType = try container.decodeIfPresent(LCStudioTargetType.self, forKey: .targetType) ?? .app
        self.buildNumber = try container.decodeIfPresent(Int.self, forKey: .buildNumber) ?? 1
        self.marketingVersion = try container.decodeIfPresent(String.self, forKey: .marketingVersion) ?? "1.0"
        self.usageDescriptions = try container.decodeIfPresent([String: String].self, forKey: .usageDescriptions) ?? [:]
        self.remoteBuilderURL = try container.decodeIfPresent(String.self, forKey: .remoteBuilderURL) ?? ""
        self.remoteBuilderToken = try container.decodeIfPresent(String.self, forKey: .remoteBuilderToken) ?? ""
        self.remoteBuilderAuthMode = try container.decodeIfPresent(LCAgentAuthMode.self, forKey: .remoteBuilderAuthMode) ?? .bearer
        self.remoteBuilderAuthHeaderName = try container.decodeIfPresent(String.self, forKey: .remoteBuilderAuthHeaderName) ?? "X-API-Key"
        self.preferredBackend = try container.decodeIfPresent(LCStudioToolchainBackendKind.self, forKey: .preferredBackend) ?? .auto
        self.linkedFrameworks = try container.decodeIfPresent([String].self, forKey: .linkedFrameworks) ?? []
        self.swiftFlags = try container.decodeIfPresent([String].self, forKey: .swiftFlags) ?? []
        self.cFlags = try container.decodeIfPresent([String].self, forKey: .cFlags) ?? []
        self.bridgingHeaderPath = try container.decodeIfPresent(String.self, forKey: .bridgingHeaderPath)
        self.infoPlistEntries = try container.decodeIfPresent([String: LCJSONValue].self, forKey: .infoPlistEntries) ?? [:]
        self.entitlements = try container.decodeIfPresent([String: LCJSONValue].self, forKey: .entitlements) ?? [:]
        self.maxCompileJobs = try container.decodeIfPresent(Int.self, forKey: .maxCompileJobs) ?? 0
        self.lowMemoryMode = try container.decodeIfPresent(Bool.self, forKey: .lowMemoryMode) ?? false
        self.linuxContainerId = try container.decodeIfPresent(String.self, forKey: .linuxContainerId)
        self.linuxEntryCommand = try container.decodeIfPresent(String.self, forKey: .linuxEntryCommand)
        self.linuxDevPort = try container.decodeIfPresent(Int.self, forKey: .linuxDevPort)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sdkVersion, forKey: .sdkVersion)
        try container.encode(minimumIOSVersion, forKey: .minimumIOSVersion)
        try container.encode(swiftLanguageVersion, forKey: .swiftLanguageVersion)
        try container.encode(strictConcurrency, forKey: .strictConcurrency)
        try container.encode(optimizationLevel, forKey: .optimizationLevel)
        try container.encode(customCompilationConditions, forKey: .customCompilationConditions)
        try container.encode(extraLinkerFlags, forKey: .extraLinkerFlags)
        try container.encode(targetType, forKey: .targetType)
        try container.encode(buildNumber, forKey: .buildNumber)
        try container.encode(marketingVersion, forKey: .marketingVersion)
        try container.encode(usageDescriptions, forKey: .usageDescriptions)
        try container.encode(remoteBuilderURL, forKey: .remoteBuilderURL)
        // Never write plaintext tokens back to build-settings.json; secrets belong in Keychain.
        try container.encode("", forKey: .remoteBuilderToken)
        try container.encode(remoteBuilderAuthMode, forKey: .remoteBuilderAuthMode)
        try container.encode(remoteBuilderAuthHeaderName, forKey: .remoteBuilderAuthHeaderName)
        try container.encode(preferredBackend, forKey: .preferredBackend)
        try container.encode(linkedFrameworks, forKey: .linkedFrameworks)
        try container.encode(swiftFlags, forKey: .swiftFlags)
        try container.encode(cFlags, forKey: .cFlags)
        try container.encodeIfPresent(bridgingHeaderPath, forKey: .bridgingHeaderPath)
        try container.encode(infoPlistEntries, forKey: .infoPlistEntries)
        try container.encode(entitlements, forKey: .entitlements)
        try container.encode(maxCompileJobs, forKey: .maxCompileJobs)
        try container.encode(lowMemoryMode, forKey: .lowMemoryMode)
        try container.encodeIfPresent(linuxContainerId, forKey: .linuxContainerId)
        try container.encodeIfPresent(linuxEntryCommand, forKey: .linuxEntryCommand)
        try container.encodeIfPresent(linuxDevPort, forKey: .linuxDevPort)
    }
}

struct LCRemoteBuilderTestResult: Equatable, Sendable {
    let ok: Bool
    let message: String
    let xcodeVersion: String?
    let availableSDKs: [String]
    let latencyMs: Int

    init(
        ok: Bool,
        message: String,
        xcodeVersion: String? = nil,
        availableSDKs: [String] = [],
        latencyMs: Int = 0
    ) {
        self.ok = ok
        self.message = message
        self.xcodeVersion = xcodeVersion
        self.availableSDKs = availableSDKs
        self.latencyMs = latencyMs
    }
}

// MARK: - SDK Catalog & Installed Metadata

struct LCSDKCatalogEntry: Identifiable, Codable, Hashable, Sendable {
    var id: String { version }

    let version: String
    let displayName: String
    let minimumDeploymentTarget: String
    let validDeploymentTargets: [String]
    let estimatedDownloadMB: Int
    let installedSizeMB: Int
    let supportsSwiftTesting: Bool
    let xcodeVersionLabel: String
    let notes: String

    static let builtInCatalog: [LCSDKCatalogEntry] = [
        LCSDKCatalogEntry(
            version: "27.3",
            displayName: "iOS 27.3 SDK",
            minimumDeploymentTarget: "17.0",
            validDeploymentTargets: ["17.0", "17.5", "18.0", "18.5", "26.0", "26.2", "27.0", "27.2", "27.3"],
            estimatedDownloadMB: 76,
            installedSizeMB: 260,
            supportsSwiftTesting: true,
            xcodeVersionLabel: "Xcode 27.3",
            notes: "Latest iOS 27.3 SDK with Swift 6.4, Liquid Glass APIs, and Swift Testing. Stubs are automatically normalized for arm64 linking."
        ),
        LCSDKCatalogEntry(
            version: "27.2",
            displayName: "iOS 27.2 SDK",
            minimumDeploymentTarget: "17.0",
            validDeploymentTargets: ["17.0", "17.5", "18.0", "18.5", "26.0", "26.2", "27.0", "27.2"],
            estimatedDownloadMB: 75,
            installedSizeMB: 255,
            supportsSwiftTesting: true,
            xcodeVersionLabel: "Xcode 27.2",
            notes: "Recommended baseline SDK matching Xcode 27.2. Supports Swift 6 strict concurrency, Swift Testing, and automatic arm64e.x1-ios .tbd normalization."
        ),
        LCSDKCatalogEntry(
            version: "26.2",
            displayName: "iOS 26.2 SDK",
            minimumDeploymentTarget: "16.0",
            validDeploymentTargets: ["16.0", "17.0", "17.5", "18.0", "18.5", "26.0", "26.2"],
            estimatedDownloadMB: 72,
            installedSizeMB: 240,
            supportsSwiftTesting: true,
            xcodeVersionLabel: "Xcode 26.2",
            notes: "iOS 26.2 SDK with Liquid Glass and Swift 6.2 support for building and testing against iOS 26 devices."
        ),
        LCSDKCatalogEntry(
            version: "18.5",
            displayName: "iOS 18.5 SDK",
            minimumDeploymentTarget: "15.0",
            validDeploymentTargets: ["15.0", "16.0", "17.0", "17.5", "18.0", "18.5"],
            estimatedDownloadMB: 66,
            installedSizeMB: 215,
            supportsSwiftTesting: true,
            xcodeVersionLabel: "Xcode 16.4",
            notes: "Pre-Liquid Glass iOS 18.5 SDK for legacy compatibility targets and older device deployments."
        ),
        LCSDKCatalogEntry(
            version: "17.5",
            displayName: "iOS 17.5 SDK",
            minimumDeploymentTarget: "14.0",
            validDeploymentTargets: ["14.0", "15.0", "16.0", "16.5", "17.0", "17.5"],
            estimatedDownloadMB: 62,
            installedSizeMB: 198,
            supportsSwiftTesting: false,
            xcodeVersionLabel: "Xcode 15.4",
            notes: "iOS 17.5 SDK for older iOS 17 devices and C/ObjC/Swift compatibility builds."
        ),
        LCSDKCatalogEntry(
            version: "16.5",
            displayName: "iOS 16.5 SDK",
            minimumDeploymentTarget: "13.0",
            validDeploymentTargets: ["13.0", "14.0", "15.0", "16.0", "16.5"],
            estimatedDownloadMB: 58,
            installedSizeMB: 185,
            supportsSwiftTesting: false,
            xcodeVersionLabel: "Xcode 14.3",
            notes: "iOS 16.5 SDK for legacy arm64 compatibility targets and classic module dylibs."
        )
    ]
}

struct LCInstalledSDK: Identifiable, Codable, Hashable, Sendable {
    var id: String { version }

    let version: String
    let displayName: String
    let rootPath: String
    let platformName: String
    let validDeploymentTargets: [String]
    let hasSwiftTesting: Bool
    let tbdNormalizedForArm64: Bool
    let installedBytes: Int64
    let installedAt: Date
    let sourceKind: String

    var rootURL: URL {
        URL(fileURLWithPath: rootPath, isDirectory: true)
    }
}

// MARK: - Online SDK Discovery & Verification Models

struct LCSDKRemoteCandidate: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let version: String
    let filename: String
    let downloadURL: String
    let sourceRepo: String
    let releaseTag: String
    let sizeBytes: Int64?
    let archiveFormat: String
    let notes: String

    init(
        id: String? = nil,
        version: String,
        filename: String,
        downloadURL: String,
        sourceRepo: String,
        releaseTag: String,
        sizeBytes: Int64? = nil,
        archiveFormat: String,
        notes: String = ""
    ) {
        self.id = id ?? downloadURL
        self.version = version
        self.filename = filename
        self.downloadURL = downloadURL
        self.sourceRepo = sourceRepo
        self.releaseTag = releaseTag
        self.sizeBytes = sizeBytes
        self.archiveFormat = archiveFormat
        self.notes = notes
    }
}

struct LCSDKVerificationReport: Codable, Equatable, Sendable {
    let version: String
    let rootPath: String
    let isValid: Bool
    let hasSDKSettings: Bool
    let hasLibSystemTBD: Bool
    let hasSwiftStdlib: Bool
    let hasUIKitFramework: Bool
    let hasSwiftUIFramework: Bool
    let tbdNormalizedForArm64: Bool
    let tbdFilesChecked: Int
    let tbdFilesNeedingArm64: Int
    let diskBytes: Int64
    let issues: [String]
    let summary: String
}

// MARK: - Zero-Apple-Bytes SDK Range Index Manifest

/// Zero-Apple-bytes JSON range index schema matching Appwright's `sdk-index`
/// format, enabling verified HTTP byte-range extraction directly from Apple's
/// official Xcode XIP archives without redistributing any Apple SDK bytes.
struct LCSDKIndexManifest: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Hashable, Sendable {
        let path: String
        let sha256: String
        let offset: Int64
        let length: Int64
    }

    let sdkVersion: String
    let xipURL: String
    let totalBytes: Int64
    let files: [Entry]
}

// MARK: - SDK Manager Errors

enum LCSDKManagerError: LocalizedError, Equatable, Sendable {
    case invalidArchive(String)
    case sdkRootNotFound
    case missingLibSystem
    case extractionFailed(String)
    case invalidIndex(String)
    case networkError(String)
    case notFound(String)

    var errorDescription: String? {
        switch self {
        case .invalidArchive(let detail):
            return "Invalid SDK archive: \(detail)"
        case .sdkRootNotFound:
            return "Could not find an iPhoneOS .sdk directory containing SDKSettings.json or SDKSettings.plist."
        case .missingLibSystem:
            return "The imported SDK is incomplete: usr/lib/libSystem.tbd was not found."
        case .extractionFailed(let detail):
            return "SDK extraction failed: \(detail)"
        case .invalidIndex(let detail):
            return "Invalid SDK range index manifest: \(detail)"
        case .networkError(let detail):
            return "SDK download network error: \(detail)"
        case .notFound(let detail):
            return "SDK not found: \(detail)"
        }
    }
}
