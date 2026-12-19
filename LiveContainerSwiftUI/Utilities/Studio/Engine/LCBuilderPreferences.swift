//
//  LCBuilderPreferences.swift
//  LiveContainerSwiftUI
//
//  Global JIT-less compiler preferences, Jetsam/memory telemetry helpers,
//  and cache inspection/cleanup scope models for LiveContainer Studio Builder.
//

import Darwin
import Foundation
import Observation
import os
#if canImport(os.proc)
import os.proc
#endif

// MARK: - Cache Cleanup Scope

enum LCStudioCacheScope: String, CaseIterable, Identifiable, Sendable {
    case projectBuild = "project_build"
    case allProjectBuilds = "all_project_builds"
    case moduleCache = "module_cache"
    case exports = "exports"
    case toolchainTemp = "toolchain_temp"
    case all = "all"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .projectBuild:
            return "Current Project Build (.build)"
        case .allProjectBuilds:
            return "All Project Builds"
        case .moduleCache:
            return "Clang / Swift Module Cache"
        case .exports:
            return "Exported Artifacts (LCExports)"
        case .toolchainTemp:
            return "Toolchain & Import Temporary Files"
        case .all:
            return "All Studio Caches & Temp Files"
        }
    }

    var systemImage: String {
        switch self {
        case .projectBuild:
            return "hammer.circle"
        case .allProjectBuilds:
            return "folder.badge.minus"
        case .moduleCache:
            return "archivebox"
        case .exports:
            return "square.and.arrow.up.on.square"
        case .toolchainTemp:
            return "trash.circle"
        case .all:
            return "sparkles.rectangle.stack"
        }
    }
}

// MARK: - Cache & Memory Telemetry Report

struct LCStudioCacheReport: Sendable {
    let sdksTotalBytes: Int64
    let moduleCacheBytes: Int64
    let projectBuildsBytes: Int64
    let selectedProjectBuildBytes: Int64?
    let exportsBytes: Int64
    let toolchainBytes: Int64
    let availableMemoryBytes: UInt64
    let physicalMemoryBytes: UInt64
    let currentFootprintBytes: UInt64
    let perSDKBytes: [(version: String, sdkBytes: Int64, cacheBytes: Int64)]
    let perProjectBuildBytes: [(projectId: String, name: String, bytes: Int64)]

    var totalReclaimableCacheBytes: Int64 {
        moduleCacheBytes + projectBuildsBytes + exportsBytes
    }

    var totalStorageBytes: Int64 {
        sdksTotalBytes + moduleCacheBytes + projectBuildsBytes + exportsBytes + toolchainBytes
    }

    static let empty = LCStudioCacheReport(
        sdksTotalBytes: 0,
        moduleCacheBytes: 0,
        projectBuildsBytes: 0,
        selectedProjectBuildBytes: nil,
        exportsBytes: 0,
        toolchainBytes: 0,
        availableMemoryBytes: 0,
        physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
        currentFootprintBytes: 0,
        perSDKBytes: [],
        perProjectBuildBytes: []
    )
}

// MARK: - Global Builder Preferences

@MainActor
@Observable
final class LCBuilderGlobalPreferences {
    static let shared = LCBuilderGlobalPreferences()

    static let memoryCapPresetsMB: [Int] = [0, 512, 768, 1024, 1536]
    static let parallelJobPresets: [Int] = [0, 1, 2, 3, 4]

    private enum Keys {
        static let memoryCapMB = "LCStudio.Builder.MemoryCapMB"
        static let maxParallelJobs = "LCStudio.Builder.MaxParallelJobs"
        static let lowMemoryMode = "LCStudio.Builder.LowMemoryMode"
        static let autoInstallBuiltModules = "LCStudio.Builder.AutoInstallBuiltModules"
        static let defaultModuleFolder = "LCStudio.Builder.DefaultModuleFolder"
        static let autoEnableBuiltModules = "LCStudio.Builder.AutoEnableBuiltModules"
        static let defaultModuleAssignBundleID = "LCStudio.Builder.DefaultModuleAssignBundleID"
        static let customToolchainURL = "LCStudio.Builder.CustomToolchainURL"
        static let liveLintEnabled = "LCStudio.Builder.LiveLintEnabled"
        static let liveTypecheckEnabled = "LCStudio.Builder.LiveTypecheckEnabled"
        static let liveLinuxLintEnabled = "LCStudio.Builder.LiveLinuxLintEnabled"
    }

    /// Memory budget cap in MB (`0` = Auto, `512`, `768`, `1024`, `1536`).
    var memoryCapMB: Int {
        didSet {
            let clamped = max(0, min(memoryCapMB, 4096))
            if clamped != memoryCapMB {
                memoryCapMB = clamped
                return
            }
            UserDefaults.standard.set(memoryCapMB, forKey: Keys.memoryCapMB)
        }
    }

    /// Maximum parallel compile/link threads (`0` = Auto, `1...4`).
    var maxParallelJobs: Int {
        didSet {
            let clamped = max(0, min(maxParallelJobs, 4))
            if clamped != maxParallelJobs {
                maxParallelJobs = clamped
                return
            }
            UserDefaults.standard.set(maxParallelJobs, forKey: Keys.maxParallelJobs)
        }
    }

    /// When enabled, disables debug info (`-g`) and whole-module optimization to keep RSS under Jetsam limits.
    var lowMemoryMode: Bool {
        didSet {
            UserDefaults.standard.set(lowMemoryMode, forKey: Keys.lowMemoryMode)
        }
    }

    /// Automatically install built `.moduleDylib` artifacts into LiveContainer's `Modules/` directory.
    var autoInstallBuiltModules: Bool {
        didSet {
            UserDefaults.standard.set(autoInstallBuiltModules, forKey: Keys.autoInstallBuiltModules)
        }
    }

    /// Target subfolder under `Modules/` (`""` = Global `Modules/`).
    var defaultModuleFolder: String {
        didSet {
            UserDefaults.standard.set(defaultModuleFolder, forKey: Keys.defaultModuleFolder)
        }
    }

    /// Automatically ensure module loading is enabled for the assigned app after installing a built module.
    var autoEnableBuiltModules: Bool {
        didSet {
            UserDefaults.standard.set(autoEnableBuiltModules, forKey: Keys.autoEnableBuiltModules)
        }
    }

    /// Optional target app bundle identifier to auto-assign the built module folder to (`""` = None).
    var defaultModuleAssignBundleID: String {
        didSet {
            UserDefaults.standard.set(defaultModuleAssignBundleID, forKey: Keys.defaultModuleAssignBundleID)
        }
    }

    /// Optional custom remote builder URL or local toolchain path used when `preferredBackend == .custom`.
    var customToolchainURL: String {
        didSet {
            UserDefaults.standard.set(customToolchainURL, forKey: Keys.customToolchainURL)
        }
    }

    /// Tier 1: Real-time structural & static lint diagnostics (zero compiler cost).
    var liveLintEnabled: Bool {
        didSet {
            UserDefaults.standard.set(liveLintEnabled, forKey: Keys.liveLintEnabled)
        }
    }

    /// Tier 2: Background on-device Swift `-typecheck` and Clang `-fsyntax-only` diagnostics.
    var liveTypecheckEnabled: Bool {
        didSet {
            UserDefaults.standard.set(liveTypecheckEnabled, forKey: Keys.liveTypecheckEnabled)
        }
    }

    /// Tier 3: Background Linux OS CLI linters (`tsc`, `eslint`, `ruff`, `shellcheck`) when Linux OS is running.
    var liveLinuxLintEnabled: Bool {
        didSet {
            UserDefaults.standard.set(liveLinuxLintEnabled, forKey: Keys.liveLinuxLintEnabled)
        }
    }

    private init() {
        let defaults = UserDefaults.standard

        let savedCap = defaults.object(forKey: Keys.memoryCapMB) as? Int ?? 0
        self.memoryCapMB = max(0, min(savedCap, 4096))

        let savedJobs = defaults.object(forKey: Keys.maxParallelJobs) as? Int ?? 0
        self.maxParallelJobs = max(0, min(savedJobs, 4))

        self.lowMemoryMode = defaults.bool(forKey: Keys.lowMemoryMode)

        if defaults.object(forKey: Keys.autoInstallBuiltModules) != nil {
            self.autoInstallBuiltModules = defaults.bool(forKey: Keys.autoInstallBuiltModules)
        } else {
            self.autoInstallBuiltModules = true
        }

        self.defaultModuleFolder = defaults.string(forKey: Keys.defaultModuleFolder) ?? ""

        if defaults.object(forKey: Keys.autoEnableBuiltModules) != nil {
            self.autoEnableBuiltModules = defaults.bool(forKey: Keys.autoEnableBuiltModules)
        } else {
            self.autoEnableBuiltModules = true
        }

        self.defaultModuleAssignBundleID = defaults.string(forKey: Keys.defaultModuleAssignBundleID) ?? ""
        self.customToolchainURL = defaults.string(forKey: Keys.customToolchainURL) ?? ""

        if defaults.object(forKey: Keys.liveLintEnabled) != nil {
            self.liveLintEnabled = defaults.bool(forKey: Keys.liveLintEnabled)
        } else {
            self.liveLintEnabled = true
        }

        if defaults.object(forKey: Keys.liveTypecheckEnabled) != nil {
            self.liveTypecheckEnabled = defaults.bool(forKey: Keys.liveTypecheckEnabled)
        } else {
            self.liveTypecheckEnabled = true
        }

        if defaults.object(forKey: Keys.liveLinuxLintEnabled) != nil {
            self.liveLinuxLintEnabled = defaults.bool(forKey: Keys.liveLinuxLintEnabled)
        } else {
            self.liveLinuxLintEnabled = true
        }
    }

    // MARK: - Memory Telemetry

    nonisolated static func currentFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride
        )
        let status = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { reboundPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), reboundPtr, &count)
            }
        }
        guard status == KERN_SUCCESS else { return 0 }
        return UInt64(info.phys_footprint)
    }

    nonisolated static func availableMemoryBytes() -> UInt64 {
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        return UInt64(clamping: os_proc_available_memory())
        #else
        let physical = ProcessInfo.processInfo.physicalMemory
        let footprint = currentFootprintBytes()
        return physical > footprint ? (physical - footprint) : 0
        #endif
    }

    // MARK: - Effective Parallelism & Low-Memory Resolution

    var effectiveCompileJobs: Int {
        Self.computeEffectiveJobs(
            lowMemoryMode: lowMemoryMode,
            maxParallelJobs: maxParallelJobs,
            memoryCapMB: memoryCapMB
        )
    }

    func resolvedCompileJobs(projectOverride: Int?, projectLowMemoryMode: Bool) -> Int {
        let effectiveLowMem = shouldUseLowMemoryMode(projectLowMemoryMode: projectLowMemoryMode)
        if effectiveLowMem {
            return 1
        }
        if let projectOverride, projectOverride > 0 {
            return max(1, min(projectOverride, 4))
        }
        return effectiveCompileJobs
    }

    func shouldUseLowMemoryMode(projectLowMemoryMode: Bool) -> Bool {
        if lowMemoryMode || projectLowMemoryMode {
            return true
        }
        let available = Self.availableMemoryBytes()
        if available > 0 && available < 384 * 1024 * 1024 {
            return true
        }
        if memoryCapMB > 0 {
            let capBytes = UInt64(memoryCapMB) * 1024 * 1024
            if capBytes <= 512 * 1024 * 1024 {
                return true
            }
            let current = Self.currentFootprintBytes()
            if current > 0 && current >= (capBytes * 8) / 10 {
                return true
            }
        }
        return false
    }

    nonisolated static func computeEffectiveJobs(
        lowMemoryMode: Bool,
        maxParallelJobs: Int,
        memoryCapMB: Int
    ) -> Int {
        if lowMemoryMode {
            return 1
        }
        if maxParallelJobs > 0 {
            return max(1, min(maxParallelJobs, 4))
        }

        let physicalGB = Double(ProcessInfo.processInfo.physicalMemory) / Double(1024 * 1024 * 1024)
        let availableMB = Double(availableMemoryBytes()) / Double(1024 * 1024)
        let cpuHalf = max(1, ProcessInfo.processInfo.activeProcessorCount / 2)

        if (memoryCapMB > 0 && memoryCapMB <= 512) || physicalGB < 3.5 || (availableMB > 0 && availableMB < 512) {
            return 1
        }
        if (memoryCapMB > 0 && memoryCapMB <= 768) || physicalGB < 5.5 || (availableMB > 0 && availableMB < 900) {
            return min(2, cpuHalf)
        }
        if memoryCapMB > 0 && memoryCapMB <= 1024 {
            return min(3, cpuHalf)
        }
        return min(4, max(2, cpuHalf))
    }

    func resetToDefaults() {
        memoryCapMB = 0
        maxParallelJobs = 0
        lowMemoryMode = false
        autoInstallBuiltModules = true
        defaultModuleFolder = ""
        autoEnableBuiltModules = true
        defaultModuleAssignBundleID = ""
        customToolchainURL = ""
        liveLintEnabled = true
        liveTypecheckEnabled = true
        liveLinuxLintEnabled = true
    }
}
