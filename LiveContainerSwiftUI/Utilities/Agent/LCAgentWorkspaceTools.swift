//
//  LCAgentWorkspaceTools.swift
//  LiveContainerSwiftUI
//
//  Studio project store (with strict path-traversal & symlink escape guards),
//  pluggable on-device build bridge, and LiveContainer-native tool registry for
//  workspace editing, Multitask/Debug Studio control, Binary Dump queries,
//  Apple DocC lookup, project notes, and structured user questions.
//

import Foundation

// MARK: - Pluggable Compiler / Export Bridge (Milestone 4 Hook)

protocol LCAgentBuildBridge: Sendable {
    func buildProject(projectId: String, configuration: String) async throws -> String
    func exportIPA(projectId: String) async throws -> String
}

// MARK: - Tool Execution Outcome

struct LCAgentToolExecutionOutcome: Sendable {
    let content: String
    let isError: Bool
    let imageBase64: String?
    let fileChange: LCAgentFileChangeSummary?
    let pendingQuestions: [LCAgentQuestion]?

    init(
        content: String,
        isError: Bool = false,
        imageBase64: String? = nil,
        fileChange: LCAgentFileChangeSummary? = nil,
        pendingQuestions: [LCAgentQuestion]? = nil
    ) {
        self.content = content
        self.isError = isError
        self.imageBase64 = imageBase64
        self.fileChange = fileChange
        self.pendingQuestions = pendingQuestions
    }
}

// MARK: - Studio Project Store

enum LCStudioProjectStoreError: LocalizedError, Sendable {
    case invalidProjectId(String)
    case invalidProjectName
    case projectNotFound(String)
    case unsafeRelativePath(String)
    case fileNotFound(String)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidProjectId(let id):
            return "Invalid Studio project ID: '\(id)'."
        case .invalidProjectName:
            return "Project name must not be empty."
        case .projectNotFound(let id):
            return "Studio project '\(id)' was not found."
        case .unsafeRelativePath(let path):
            return "Blocked unsafe or out-of-sandbox path: '\(path)'."
        case .fileNotFound(let path):
            return "File not found in project: '\(path)'."
        case .ioFailed(let detail):
            return "Studio project I/O error: \(detail)"
        }
    }
}

enum LCStudioProjectStore {
    private static var rootURL: URL {
        LCPath.studioProjectsPath
    }

    static func projectDirectory(id: String) -> URL {
        let safeId = sanitizedSingleComponent(id, fallback: "invalid-project")
        return rootURL.appendingPathComponent(safeId, isDirectory: true)
    }

    static func listProjects() -> [LCStudioProjectInfo] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootURL.path),
              let entries = try? fm.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        var projects: [LCStudioProjectInfo] = []
        for url in entries {
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true,
                  values.isSymbolicLink != true else {
                continue
            }
            let manifestURL = url.appendingPathComponent("project.json")
            if let info = decodeProjectInfo(at: manifestURL) {
                projects.append(info)
            }
        }

        return projects.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    static func loadProject(id: String) -> LCStudioProjectInfo? {
        guard isSafeSingleComponent(id) else { return nil }
        let manifestURL = projectDirectory(id: id).appendingPathComponent("project.json")
        return decodeProjectInfo(at: manifestURL)
    }

    static func createProject(
        name: String,
        bundleIdentifier: String? = nil,
        template: String = "swiftui",
        sdkVersion: String? = nil,
        minimumIOSVersion: String? = nil
    ) throws -> LCStudioProjectInfo {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw LCStudioProjectStoreError.invalidProjectName
        }

        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)

        let slug = makeSlug(from: trimmedName)
        let shortUUID = String(UUID().uuidString.prefix(8)).lowercased()
        let projectId = "\(slug)-\(shortUUID)"
        let projectDir = rootURL.appendingPathComponent(projectId, isDirectory: true)

        let resolvedBundleId: String
        if let explicit = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            resolvedBundleId = explicit
        } else {
            let bundleSlug = slug.replacingOccurrences(of: "_", with: "-")
            resolvedBundleId = "com.livecontainer.studio.\(bundleSlug)"
        }

        let resolvedSDKVersion: String = {
            if let explicit = sdkVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty {
                return explicit
            }
            if let savedDefault = UserDefaults.standard.string(forKey: "LCStudio.DefaultSDKVersion")?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !savedDefault.isEmpty {
                return savedDefault
            }
            return "27.2"
        }()

        let resolvedMinIOS: String = {
            if let explicit = minimumIOSVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty {
                return explicit
            }
            return "17.0"
        }()

        let now = Date()
        let info = LCStudioProjectInfo(
            id: projectId,
            name: trimmedName,
            bundleIdentifier: resolvedBundleId,
            sdkVersion: resolvedSDKVersion,
            minimumIOSVersion: resolvedMinIOS,
            createdAt: now,
            updatedAt: now
        )

        let sourcesDir = projectDir.appendingPathComponent("Sources", isDirectory: true)
        let resourcesDir = projectDir.appendingPathComponent("Resources", isDirectory: true)
        let testsDir = projectDir.appendingPathComponent("Tests", isDirectory: true)
        let agentDir = projectDir.appendingPathComponent("agent", isDirectory: true)

        let typePrefix = makeSwiftIdentifier(from: trimmedName)
        let canonicalTemplate = normalizeTemplateName(template)
        let targetType: LCStudioTargetType

        if let multiLangTargetType = LCStudioMultiLangTemplates.targetType(for: canonicalTemplate),
           let multiLangFiles = LCStudioMultiLangTemplates.files(for: canonicalTemplate, projectName: trimmedName) {
            targetType = multiLangTargetType
            try fm.createDirectory(at: projectDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: agentDir, withIntermediateDirectories: true)

            let canonicalProjectRootURL = projectDir.resolvingSymlinksInPath().standardizedFileURL
            let canonicalProjectRoot = canonicalProjectRootURL.path
            let rootPrefix = canonicalProjectRoot.hasSuffix("/") ? canonicalProjectRoot : canonicalProjectRoot + "/"

            for (relativePath, content) in multiLangFiles.sorted(by: { $0.key < $1.key }) {
                let trimmedPath = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard !trimmedPath.isEmpty,
                      !trimmedPath.contains(".."),
                      !trimmedPath.contains("\\"),
                      !trimmedPath.contains("\0") else {
                    continue
                }
                let fileURL = canonicalProjectRootURL.appendingPathComponent(trimmedPath).standardizedFileURL
                guard fileURL.path.hasPrefix(rootPrefix) else { continue }
                try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try content.write(to: fileURL, atomically: true, encoding: .utf8)
            }

            if multiLangFiles["agent/notes.md"] == nil {
                let notesMarkdown = """
                # \(trimmedName) — Agent Notes

                - Bundle Identifier: `\(resolvedBundleId)`
                - Template: `\(canonicalTemplate)`
                - Target Type: `\(multiLangTargetType.rawValue)`
                - Runtime: On-device Linux OS Workspace

                ## Architecture & Decisions
                - Initial multi-language `\(canonicalTemplate)` scaffold created.
                """
                try notesMarkdown.write(to: agentDir.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
            }
        } else {
            try fm.createDirectory(at: sourcesDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: testsDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: agentDir, withIntermediateDirectories: true)

            switch canonicalTemplate {
        case "module_dylib":
            targetType = .moduleDylib
            let moduleEntrySwift = """
            //
            //  ModuleEntry.swift
            //  \(trimmedName) (LiveContainer Module .dylib)
            //

            import Foundation
            import ObjectiveC.runtime

            @_cdecl("LCModuleInitialize")
            public func LCModuleInitialize() {
                let bundleId = Bundle.main.bundleIdentifier ?? "unknown"
                NSLog("[\\(bundleId)] \(trimmedName) module loaded via LiveContainer Studio.")
            }
            """
            let notesMarkdown = """
            # \(trimmedName) — Agent Notes

            - Bundle Identifier: `\(resolvedBundleId)`
            - Template: `module_dylib`
            - Target Type: `module_dylib` (LiveContainer Module `.dylib`)
            - Target SDK: iOS \(info.sdkVersion) (min iOS \(info.minimumIOSVersion))

            ## Architecture & Decisions
            - Initial LiveContainer Swift module `.dylib` scaffold created with `@_cdecl("LCModuleInitialize")` entry point.
            """
            try moduleEntrySwift.write(to: sourcesDir.appendingPathComponent("ModuleEntry.swift"), atomically: true, encoding: .utf8)
            try notesMarkdown.write(to: agentDir.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)

        case "module_dylib_objc":
            targetType = .moduleDylib
            let moduleEntryObjC = makeStarterObjCModuleSource(appName: trimmedName, typePrefix: typePrefix)
            let notesMarkdown = """
            # \(trimmedName) — Agent Notes

            - Bundle Identifier: `\(resolvedBundleId)`
            - Template: `module_dylib_objc`
            - Target Type: `module_dylib` (Objective-C LiveContainer Module `.dylib`)
            - Target SDK: iOS \(info.sdkVersion) (min iOS \(info.minimumIOSVersion))

            ## Architecture & Decisions
            - Initial Objective-C module `.dylib` scaffold created in `Sources/ModuleEntry.m` with `__attribute__((constructor))` and safe `objc/runtime.h` swizzle helper.
            """
            try moduleEntryObjC.write(to: sourcesDir.appendingPathComponent("ModuleEntry.m"), atomically: true, encoding: .utf8)
            try notesMarkdown.write(to: agentDir.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)

        case "module_dylib_c":
            targetType = .moduleDylib
            let moduleEntryC = makeStarterCModuleSource(appName: trimmedName)
            let notesMarkdown = """
            # \(trimmedName) — Agent Notes

            - Bundle Identifier: `\(resolvedBundleId)`
            - Template: `module_dylib_c`
            - Target Type: `module_dylib` (C LiveContainer Module `.dylib`)
            - Target SDK: iOS \(info.sdkVersion) (min iOS \(info.minimumIOSVersion))

            ## Architecture & Decisions
            - Initial C module `.dylib` scaffold created in `Sources/module_entry.c` with `__attribute__((constructor))` and exported `LCModuleInitialize`.
            """
            try moduleEntryC.write(to: sourcesDir.appendingPathComponent("module_entry.c"), atomically: true, encoding: .utf8)
            try notesMarkdown.write(to: agentDir.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)

        case "framework":
            targetType = .framework
            let headersDir = projectDir.appendingPathComponent("Headers", isDirectory: true)
            let modulesDir = projectDir.appendingPathComponent("Modules", isDirectory: true)
            try fm.createDirectory(at: headersDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: modulesDir, withIntermediateDirectories: true)

            let frameworkSwift = makeStarterFrameworkSwift(typePrefix: typePrefix, appName: trimmedName)
            let umbrellaHeader = makeStarterFrameworkHeader(typePrefix: typePrefix, appName: trimmedName)
            let moduleMap = makeStarterFrameworkModuleMap(typePrefix: typePrefix)
            let starterTestSwift = makeStarterTestsSwift(typePrefix: typePrefix, appName: trimmedName)
            let notesMarkdown = """
            # \(trimmedName) — Agent Notes

            - Bundle Identifier: `\(resolvedBundleId)`
            - Template: `framework`
            - Target Type: `framework` (Dynamic `.framework`)
            - Target SDK: iOS \(info.sdkVersion) (min iOS \(info.minimumIOSVersion))

            ## Architecture & Decisions
            - Initial iOS framework scaffold created with `Sources/\(typePrefix).swift`, `Headers/\(typePrefix).h`, and `Modules/module.modulemap`.
            """
            try frameworkSwift.write(to: sourcesDir.appendingPathComponent("\(typePrefix).swift"), atomically: true, encoding: .utf8)
            try umbrellaHeader.write(to: headersDir.appendingPathComponent("\(typePrefix).h"), atomically: true, encoding: .utf8)
            try moduleMap.write(to: modulesDir.appendingPathComponent("module.modulemap"), atomically: true, encoding: .utf8)
            try starterTestSwift.write(to: testsDir.appendingPathComponent("\(typePrefix)Tests.swift"), atomically: true, encoding: .utf8)
            try notesMarkdown.write(to: agentDir.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)

        case "uikit":
            targetType = .app
            let appDelegateSwift = makeStarterUIKitAppDelegate(appName: trimmedName)
            let sceneDelegateSwift = makeStarterUIKitSceneDelegate(appName: trimmedName)
            let viewControllerSwift = makeStarterUIKitViewController(appName: trimmedName)
            let starterTestSwift = makeStarterTestsSwift(typePrefix: typePrefix, appName: trimmedName)
            let notesMarkdown = """
            # \(trimmedName) — Agent Notes

            - Bundle Identifier: `\(resolvedBundleId)`
            - Template: `uikit`
            - Target Type: `app` (UIKit App)
            - Target SDK: iOS \(info.sdkVersion) (min iOS \(info.minimumIOSVersion))

            ## Architecture & Decisions
            - Initial UIKit app scaffold created with `AppDelegate.swift`, `SceneDelegate.swift`, and `ViewController.swift`.
            """
            try appDelegateSwift.write(to: sourcesDir.appendingPathComponent("AppDelegate.swift"), atomically: true, encoding: .utf8)
            try sceneDelegateSwift.write(to: sourcesDir.appendingPathComponent("SceneDelegate.swift"), atomically: true, encoding: .utf8)
            try viewControllerSwift.write(to: sourcesDir.appendingPathComponent("ViewController.swift"), atomically: true, encoding: .utf8)
            try starterTestSwift.write(to: testsDir.appendingPathComponent("\(typePrefix)Tests.swift"), atomically: true, encoding: .utf8)
            try notesMarkdown.write(to: agentDir.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)

        case "multi_target":
            targetType = .app
            let helperDir = sourcesDir.appendingPathComponent("ModuleHelper", isDirectory: true)
            try fm.createDirectory(at: helperDir, withIntermediateDirectories: true)

            let appSwift = makeStarterAppSwift(typePrefix: typePrefix, appName: trimmedName)
            let contentViewSwift = makeStarterMultiTargetContentViewSwift(typePrefix: typePrefix, appName: trimmedName)
            let moduleBridgeSwift = makeStarterMultiTargetModuleHelperSwift(typePrefix: typePrefix, appName: trimmedName)
            let starterTestSwift = makeStarterTestsSwift(typePrefix: typePrefix, appName: trimmedName)
            let notesMarkdown = """
            # \(trimmedName) — Agent Notes

            - Bundle Identifier: `\(resolvedBundleId)`
            - Template: `multi_target`
            - Target Type: `app` (App + Module Helper multi-target layout)
            - Target SDK: iOS \(info.sdkVersion) (min iOS \(info.minimumIOSVersion))

            ## Architecture & Decisions
            - Initial multi-target scaffold created with SwiftUI host app (`Sources/App.swift`, `Sources/ContentView.swift`) and shared module helper (`Sources/ModuleHelper/ModuleBridge.swift`).
            """
            try appSwift.write(to: sourcesDir.appendingPathComponent("App.swift"), atomically: true, encoding: .utf8)
            try contentViewSwift.write(to: sourcesDir.appendingPathComponent("ContentView.swift"), atomically: true, encoding: .utf8)
            try moduleBridgeSwift.write(to: helperDir.appendingPathComponent("ModuleBridge.swift"), atomically: true, encoding: .utf8)
            try starterTestSwift.write(to: testsDir.appendingPathComponent("\(typePrefix)Tests.swift"), atomically: true, encoding: .utf8)
            try notesMarkdown.write(to: agentDir.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)

        default:
            targetType = .app
            let appSwift = makeStarterAppSwift(typePrefix: typePrefix, appName: trimmedName)
            let contentViewSwift = makeStarterContentViewSwift(
                appName: trimmedName,
                template: canonicalTemplate
            )
            let starterTestSwift = makeStarterTestsSwift(typePrefix: typePrefix, appName: trimmedName)
            let notesMarkdown = """
            # \(trimmedName) — Agent Notes

            - Bundle Identifier: `\(resolvedBundleId)`
            - Template: `\(canonicalTemplate)`
            - Target Type: `app` (SwiftUI App)
            - Target SDK: iOS \(info.sdkVersion) (min iOS \(info.minimumIOSVersion))

            ## Architecture & Decisions
            - Initial SwiftUI app scaffold created.
            """

            try appSwift.write(to: sourcesDir.appendingPathComponent("App.swift"), atomically: true, encoding: .utf8)
            try contentViewSwift.write(to: sourcesDir.appendingPathComponent("ContentView.swift"), atomically: true, encoding: .utf8)
            try starterTestSwift.write(to: testsDir.appendingPathComponent("\(typePrefix)Tests.swift"), atomically: true, encoding: .utf8)
            try notesMarkdown.write(to: agentDir.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
            }
        }

        var initialSettings = LCStudioBuildSettings()
        initialSettings.sdkVersion = info.sdkVersion
        initialSettings.minimumIOSVersion = info.minimumIOSVersion
        initialSettings.targetType = targetType
        if let defaultPort = LCStudioMultiLangTemplates.defaultPort(for: canonicalTemplate) {
            initialSettings.linuxDevPort = defaultPort
        }
        let settingsEncoder = JSONEncoder()
        settingsEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let settingsData = try settingsEncoder.encode(initialSettings)
        try settingsData.write(to: projectDir.appendingPathComponent("build-settings.json"), options: .atomic)

        try saveProjectInfo(info, to: projectDir.appendingPathComponent("project.json"))

        return info
    }

    static func cloneProject(
        id: String,
        newName: String,
        newBundleIdentifier: String? = nil
    ) throws -> LCStudioProjectInfo {
        guard isSafeSingleComponent(id) else {
            throw LCStudioProjectStoreError.invalidProjectId(id)
        }
        guard let sourceProject = loadProject(id: id) else {
            throw LCStudioProjectStoreError.projectNotFound(id)
        }
        let trimmedName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw LCStudioProjectStoreError.invalidProjectName
        }

        let fm = FileManager.default
        let sourceDir = projectDirectory(id: id)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: sourceDir.path, isDirectory: &isDir), isDir.boolValue else {
            throw LCStudioProjectStoreError.projectNotFound(id)
        }

        let slug = makeSlug(from: trimmedName)
        let shortUUID = String(UUID().uuidString.prefix(8)).lowercased()
        let newId = "\(slug)-\(shortUUID)"
        let destDir = rootURL.appendingPathComponent(newId, isDirectory: true)

        let resolvedBundleId: String
        if let explicit = newBundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            guard isValidBundleIdentifier(explicit) else {
                throw LCStudioProjectStoreError.ioFailed("Invalid bundle identifier '\(explicit)'.")
            }
            resolvedBundleId = explicit
        } else {
            let bundleSlug = slug.replacingOccurrences(of: "_", with: "-")
            resolvedBundleId = "com.livecontainer.studio.\(bundleSlug)"
        }

        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        let canonicalSourceRoot = sourceDir.resolvingSymlinksInPath().standardizedFileURL.path
        let sourcePrefix = canonicalSourceRoot.hasSuffix("/") ? canonicalSourceRoot : canonicalSourceRoot + "/"

        do {
            try copyProjectContentsForClone(
                from: sourceDir,
                to: destDir,
                sourcePrefix: sourcePrefix,
                isProjectRoot: true,
                fileManager: fm
            )

            // Ensure copied build-settings.json never retains a legacy plaintext remoteBuilderToken.
            let destSettingsURL = destDir.appendingPathComponent("build-settings.json")
            if fm.fileExists(atPath: destSettingsURL.path),
               let data = try? Data(contentsOf: destSettingsURL) {
                if var decoded = try? JSONDecoder().decode(LCStudioBuildSettings.self, from: data) {
                    decoded.remoteBuilderToken = ""
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    let cleanData = try encoder.encode(decoded)
                    try cleanData.write(to: destSettingsURL, options: .atomic)
                } else if var jsonObj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    jsonObj["remoteBuilderToken"] = ""
                    let cleanData = try JSONSerialization.data(withJSONObject: jsonObj, options: [.prettyPrinted, .sortedKeys])
                    try cleanData.write(to: destSettingsURL, options: .atomic)
                }
            }

            let now = Date()
            let clonedInfo = LCStudioProjectInfo(
                id: newId,
                name: trimmedName,
                bundleIdentifier: resolvedBundleId,
                sdkVersion: sourceProject.sdkVersion,
                minimumIOSVersion: sourceProject.minimumIOSVersion,
                createdAt: now,
                updatedAt: now
            )
            try saveProjectInfo(clonedInfo, to: destDir.appendingPathComponent("project.json"))
            return clonedInfo
        } catch {
            try? fm.removeItem(at: destDir)
            throw error
        }
    }

    static func updateProjectMetadata(
        id: String,
        name: String? = nil,
        bundleIdentifier: String? = nil
    ) throws -> LCStudioProjectInfo {
        guard isSafeSingleComponent(id) else {
            throw LCStudioProjectStoreError.invalidProjectId(id)
        }
        guard var info = loadProject(id: id) else {
            throw LCStudioProjectStoreError.projectNotFound(id)
        }

        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw LCStudioProjectStoreError.invalidProjectName
            }
            info.name = trimmed
        }

        if let bundleIdentifier {
            let trimmed = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, isValidBundleIdentifier(trimmed) else {
                throw LCStudioProjectStoreError.ioFailed("Invalid bundle identifier '\(bundleIdentifier)'.")
            }
            info.bundleIdentifier = trimmed
        }

        info.updatedAt = Date()
        let manifestURL = projectDirectory(id: id).appendingPathComponent("project.json")
        try saveProjectInfo(info, to: manifestURL)
        return info
    }

    static func loadBuildSettings(projectId: String) -> LCStudioBuildSettings {
        guard isSafeSingleComponent(projectId) else {
            return LCStudioBuildSettings()
        }
        let settingsURL = projectDirectory(id: projectId).appendingPathComponent("build-settings.json")
        if let data = try? Data(contentsOf: settingsURL),
           var decoded = try? JSONDecoder().decode(LCStudioBuildSettings.self, from: data) {
            decoded.remoteBuilderToken = ""
            return decoded
        }

        var defaults = LCStudioBuildSettings()
        if let project = loadProject(id: projectId) {
            let projSDK = project.sdkVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            if !projSDK.isEmpty {
                defaults.sdkVersion = projSDK
            }
            let projMin = project.minimumIOSVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            if !projMin.isEmpty {
                defaults.minimumIOSVersion = projMin
            }
        }
        return defaults
    }

    static func saveBuildSettings(_ settings: LCStudioBuildSettings, projectId: String) {
        guard isSafeSingleComponent(projectId) else { return }
        let projectDir = projectDirectory(id: projectId)
        guard FileManager.default.fileExists(atPath: projectDir.path) else { return }

        var scrubbed = settings
        scrubbed.remoteBuilderToken = ""

        let settingsURL = projectDir.appendingPathComponent("build-settings.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(scrubbed) {
            try? data.write(to: settingsURL, options: .atomic)
            touchProjectUpdatedAt(id: projectId)
        }
    }

    static func deleteProject(id: String) throws {
        guard isSafeSingleComponent(id) else {
            throw LCStudioProjectStoreError.invalidProjectId(id)
        }
        let dir = rootURL.appendingPathComponent(id, isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else {
            throw LCStudioProjectStoreError.projectNotFound(id)
        }

        let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalDir = dir.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        guard canonicalDir.hasPrefix(rootPrefix) else {
            throw LCStudioProjectStoreError.invalidProjectId(id)
        }

        try fm.removeItem(at: dir)
    }

    static func listRelativeFiles(projectId: String) -> [String] {
        guard isSafeSingleComponent(projectId) else { return [] }
        let projectDir = rootURL.appendingPathComponent(projectId, isDirectory: true)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: projectDir.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let canonicalRoot = projectDir.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

        guard let enumerator = fm.enumerator(
            at: projectDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsPackageDescendants]
        ) else {
            return []
        }

        let skippedNames: Set<String> = [
            ".build", ".git", ".DS_Store", "build-settings.json",
            ".venv", "node_modules", ".next", "__pycache__", ".vite", "dist"
        ]

        var files: [String] = []
        for case let fileURL as URL in enumerator {
            let itemName = fileURL.lastPathComponent
            if skippedNames.contains(itemName) {
                if let dirVals = try? fileURL.resourceValues(forKeys: [.isDirectoryKey]),
                   dirVals.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink != true,
                  values.isRegularFile == true else {
                continue
            }
            let canonicalPath = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard canonicalPath.hasPrefix(rootPrefix) else {
                continue
            }
            let relPath = String(canonicalPath.dropFirst(rootPrefix.count))
            if relPath.isEmpty {
                continue
            }
            let components = relPath.split(separator: "/").map(String.init)
            if components.contains(where: { skippedNames.contains($0) }) {
                continue
            }
            files.append(relPath)
        }

        return files.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Resolves `relativePath` strictly inside `LCPath.studioProjectsPath/<projectId>/`,
    /// blocking `..`, absolute paths, backslashes, NUL bytes, and symlink escapes.
    static func resolveSafePath(projectId: String, relativePath: String) throws -> URL {
        guard isSafeSingleComponent(projectId) else {
            throw LCStudioProjectStoreError.invalidProjectId(projectId)
        }

        let projectDir = rootURL.appendingPathComponent(projectId, isDirectory: true)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: projectDir.path, isDirectory: &isDir), isDir.boolValue else {
            throw LCStudioProjectStoreError.projectNotFound(projectId)
        }

        // Verify projectDir itself is not a symlink escaping studioProjectsPath.
        if let dirVals = try? projectDir.resourceValues(forKeys: [.isSymbolicLinkKey]),
           dirVals.isSymbolicLink == true {
            throw LCStudioProjectStoreError.invalidProjectId(projectId)
        }

        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }

        let rawComponents = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !rawComponents.isEmpty else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }

        for comp in rawComponents {
            if comp.isEmpty || comp == "." || comp == ".." {
                throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
            }
        }

        let canonicalRootURL = projectDir.resolvingSymlinksInPath().standardizedFileURL
        let canonicalRootPath = canonicalRootURL.path
        let rootPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"

        // Walk each component from the canonical project root and reject any symlink component.
        var cursorURL = canonicalRootURL
        for comp in rawComponents {
            cursorURL.appendPathComponent(comp)
            if fm.fileExists(atPath: cursorURL.path) {
                let values = try cursorURL.resourceValues(forKeys: [.isSymbolicLinkKey])
                if values.isSymbolicLink == true {
                    throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
                }
                let resolvedStep = cursorURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolvedStep.hasPrefix(rootPrefix) else {
                    throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
                }
            }
        }

        let finalStandardized = cursorURL.standardizedFileURL
        guard finalStandardized.path.hasPrefix(rootPrefix) else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }

        // Also check the resolved path if the file already exists.
        if fm.fileExists(atPath: finalStandardized.path) {
            let resolvedFinal = finalStandardized.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedFinal.hasPrefix(rootPrefix) else {
                throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
            }
        }

        return finalStandardized
    }

    static func touchProjectUpdatedAt(id: String) {
        guard isSafeSingleComponent(id) else { return }
        let manifestURL = rootURL
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent("project.json")
        guard var info = decodeProjectInfo(at: manifestURL) else { return }
        info.updatedAt = Date()
        try? saveProjectInfo(info, to: manifestURL)
    }

    // MARK: - Internal Helpers

    private static func isSafeSingleComponent(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == value,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            return false
        }
        return true
    }

    private static func sanitizedSingleComponent(_ raw: String, fallback: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let collapsed = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        if collapsed.isEmpty || collapsed == "." || collapsed == ".." {
            return fallback
        }
        return collapsed
    }

    private static func makeSlug(from name: String) -> String {
        let lowered = name.lowercased()
        var out = ""
        var prevDash = false
        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "app" : String(trimmed.prefix(32))
    }

    private static func makeSwiftIdentifier(from name: String) -> String {
        let parts = name.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let camel = parts.map { part -> String in
            guard let first = part.first else { return "" }
            return String(first).uppercased() + part.dropFirst()
        }.joined()
        if camel.isEmpty {
            return "StudioApp"
        }
        if let first = camel.first, first.isNumber {
            return "App" + camel
        }
        return camel
    }

    private static func decodeProjectInfo(at url: URL) -> LCStudioProjectInfo? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        if let info = try? isoDecoder.decode(LCStudioProjectInfo.self, from: data) {
            return info
        }
        return try? JSONDecoder().decode(LCStudioProjectInfo.self, from: data)
    }

    private static func saveProjectInfo(_ info: LCStudioProjectInfo, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(info)
        try data.write(to: url, options: .atomic)
    }

    private static func makeStarterAppSwift(typePrefix: String, appName: String) -> String {
        """
        import SwiftUI

        @main
        struct \(typePrefix)App: App {
            var body: some Scene {
                WindowGroup {
                    ContentView()
                }
            }
        }
        """
    }

    private static func makeStarterContentViewSwift(appName: String, template: String) -> String {
        if template == "tabbed" {
            return """
            import SwiftUI

            struct ContentView: View {
                @State private var selectedTab = 0

                var body: some View {
                    TabView(selection: $selectedTab) {
                        NavigationStack {
                            VStack(spacing: 16) {
                                Image(systemName: "sparkles")
                                    .font(.largeTitle)
                                    .foregroundStyle(.tint)
                                Text("\(appName)")
                                    .font(.title2.bold())
                            }
                            .padding()
                            .navigationTitle("Home")
                        }
                        .tabItem {
                            Label("Home", systemImage: "house")
                        }
                        .tag(0)

                        NavigationStack {
                            Text("Settings")
                                .foregroundStyle(.secondary)
                                .navigationTitle("Settings")
                        }
                        .tabItem {
                            Label("Settings", systemImage: "gearshape")
                        }
                        .tag(1)
                    }
                }
            }
            """
        }

        return """
        import SwiftUI

        struct ContentView: View {
            @State private var counter = 0

            var body: some View {
                NavigationStack {
                    VStack(spacing: 20) {
                        Image(systemName: "app.dashed")
                            .font(.system(size: 48))
                            .foregroundStyle(.tint)
                        Text("\(appName)")
                            .font(.title.bold())
                        Text("Count: \\(counter)")
                            .font(.headline)
                            .monospacedDigit()
                        Button("Increment") {
                            counter += 1
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding()
                    .navigationTitle("\(appName)")
                }
            }
        }
        """
    }

    private static func makeStarterTestsSwift(typePrefix: String, appName: String) -> String {
        """
        import Foundation

        enum \(typePrefix)SmokeTests {
            static func verifyLaunchTitle() -> Bool {
                return !"\(appName)".isEmpty
            }
        }
        """
    }

    static func normalizeTemplateName(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "swiftui", "app", "list":
            return "swiftui"
        case "tabbed", "tabs":
            return "tabbed"
        case "uikit", "ui_kit":
            return "uikit"
        case "module_dylib", "module", "swift_module", "dylib":
            return "module_dylib"
        case "module_dylib_objc", "objc_module", "module_objc":
            return "module_dylib_objc"
        case "module_dylib_c", "c_module", "module_c":
            return "module_dylib_c"
        case "framework", "dynamic_framework":
            return "framework"
        case "multi_target", "multitarget", "app_and_module":
            return "multi_target"
        case "python_app", "python", "py":
            return "python_app"
        case "python_fastapi", "fastapi":
            return "python_fastapi"
        case "node_ts", "node", "typescript", "ts":
            return "node_ts"
        case "react_vite", "react", "vite":
            return "react_vite"
        case "nextjs", "next", "next_js":
            return "nextjs"
        case "webapp_static", "webapp", "web", "html", "static_web":
            return "webapp_static"
        default:
            return "swiftui"
        }
    }

    private static func isValidBundleIdentifier(_ value: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        guard !value.isEmpty,
              !value.hasPrefix("."),
              !value.hasSuffix("."),
              !value.contains("..") else {
            return false
        }
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func copyProjectContentsForClone(
        from sourceDir: URL,
        to destDir: URL,
        sourcePrefix: String,
        isProjectRoot: Bool,
        fileManager fm: FileManager
    ) throws {
        let skippedNames: Set<String> = isProjectRoot
            ? [".build", ".git", ".DS_Store", "__MACOSX", "project.json"]
            : [".build", ".git", ".DS_Store", "__MACOSX"]

        let items = try fm.contentsOfDirectory(
            at: sourceDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        )

        for item in items {
            let name = item.lastPathComponent
            if skippedNames.contains(name) { continue }

            let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if vals?.isSymbolicLink == true { continue }

            let resolved = item.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolved.hasPrefix(sourcePrefix) else { continue }

            let target = destDir.appendingPathComponent(name, isDirectory: vals?.isDirectory == true)
            if vals?.isDirectory == true {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                try copyProjectContentsForClone(
                    from: item,
                    to: target,
                    sourcePrefix: sourcePrefix,
                    isProjectRoot: false,
                    fileManager: fm
                )
            } else {
                if fm.fileExists(atPath: target.path) {
                    try fm.removeItem(at: target)
                }
                try fm.copyItem(at: item, to: target)
            }
        }
    }

    private static func makeStarterUIKitAppDelegate(appName: String) -> String {
        """
        //
        //  AppDelegate.swift
        //  \(appName)
        //

        import UIKit

        @main
        final class AppDelegate: UIResponder, UIApplicationDelegate {
            func application(
                _ application: UIApplication,
                didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
            ) -> Bool {
                return true
            }

            func application(
                _ application: UIApplication,
                configurationForConnecting connectingSceneSession: UISceneSession,
                options: UIScene.ConnectionOptions
            ) -> UISceneConfiguration {
                let config = UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
                config.delegateClass = SceneDelegate.self
                return config
            }
        }
        """
    }

    private static func makeStarterUIKitSceneDelegate(appName: String) -> String {
        """
        //
        //  SceneDelegate.swift
        //  \(appName)
        //

        import UIKit

        final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
            var window: UIWindow?

            func scene(
                _ scene: UIScene,
                willConnectTo session: UISceneSession,
                options connectionOptions: UIScene.ConnectionOptions
            ) {
                guard let windowScene = scene as? UIWindowScene else { return }
                let window = UIWindow(windowScene: windowScene)
                let rootVC = UINavigationController(rootViewController: ViewController())
                window.rootViewController = rootVC
                window.makeKeyAndVisible()
                self.window = window
            }
        }
        """
    }

    private static func makeStarterUIKitViewController(appName: String) -> String {
        """
        //
        //  ViewController.swift
        //  \(appName)
        //

        import UIKit

        final class ViewController: UIViewController {
            private var tapCount = 0
            private let countLabel = UILabel()

            override func viewDidLoad() {
                super.viewDidLoad()
                title = "\(appName)"
                view.backgroundColor = .systemBackground

                countLabel.font = .preferredFont(forTextStyle: .title2)
                countLabel.textAlignment = .center
                countLabel.text = "Taps: 0"

                var config = UIButton.Configuration.filled()
                config.title = "Tap Me"
                let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in
                    self?.incrementCounter()
                })

                let stack = UIStackView(arrangedSubviews: [countLabel, button])
                stack.axis = .vertical
                stack.spacing = 16
                stack.alignment = .center
                stack.translatesAutoresizingMaskIntoConstraints = false

                view.addSubview(stack)
                NSLayoutConstraint.activate([
                    stack.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
                    stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor)
                ])
            }

            private func incrementCounter() {
                tapCount += 1
                countLabel.text = "Taps: \\(tapCount)"
            }
        }
        """
    }

    private static func makeStarterObjCModuleSource(appName: String, typePrefix: String) -> String {
        """
        //
        //  ModuleEntry.m
        //  \(appName) (Objective-C LiveContainer Module .dylib)
        //

        #import <Foundation/Foundation.h>
        #import <objc/runtime.h>

        static BOOL \(typePrefix)SwizzleInstanceMethod(Class cls, SEL originalSelector, SEL swizzledSelector) {
            if (!cls) { return NO; }
            Method originalMethod = class_getInstanceMethod(cls, originalSelector);
            Method swizzledMethod = class_getInstanceMethod(cls, swizzledSelector);
            if (!originalMethod || !swizzledMethod) { return NO; }

            BOOL didAdd = class_addMethod(
                cls,
                originalSelector,
                method_getImplementation(swizzledMethod),
                method_getTypeEncoding(swizzledMethod)
            );
            if (didAdd) {
                class_replaceMethod(
                    cls,
                    swizzledSelector,
                    method_getImplementation(originalMethod),
                    method_getTypeEncoding(originalMethod)
                );
            } else {
                method_exchangeImplementations(originalMethod, swizzledMethod);
            }
            return YES;
        }

        __attribute__((visibility("default")))
        void LCModuleInitialize(void) {
            NSString *bundleId = NSBundle.mainBundle.bundleIdentifier ?: @"unknown";
            NSLog(@"[%@] \(appName) Objective-C module initialized.", bundleId);
        }

        __attribute__((constructor))
        static void \(typePrefix)ModuleConstructor(void) {
            @autoreleasepool {
                (void)\(typePrefix)SwizzleInstanceMethod;
                LCModuleInitialize();
            }
        }
        """
    }

    private static func makeStarterCModuleSource(appName: String) -> String {
        """
        /*
         *  module_entry.c
         *  \(appName) (C LiveContainer Module .dylib)
         */

        #include <stdint.h>
        #include <stdio.h>

        __attribute__((visibility("default")))
        void LCModuleInitialize(void) {
            fprintf(stderr, "[\(appName)] C module initialized via LiveContainer Studio.\\n");
        }

        __attribute__((constructor))
        static void lc_module_constructor(void) {
            LCModuleInitialize();
        }
        """
    }

    private static func makeStarterFrameworkSwift(typePrefix: String, appName: String) -> String {
        """
        //
        //  \(typePrefix).swift
        //  \(appName) Framework
        //

        import Foundation

        public struct \(typePrefix)Kit: Sendable {
            public static let version = "1.0.0"

            public init() {}

            public func greeting(for name: String = "\(appName)") -> String {
                "Hello from \\(name) (\\(Self.version))"
            }
        }
        """
    }

    private static func makeStarterFrameworkHeader(typePrefix: String, appName: String) -> String {
        """
        //
        //  \(typePrefix).h
        //  \(appName)
        //

        #import <Foundation/Foundation.h>

        FOUNDATION_EXPORT double \(typePrefix)VersionNumber;
        FOUNDATION_EXPORT const unsigned char \(typePrefix)VersionString[];
        """
    }

    private static func makeStarterFrameworkModuleMap(typePrefix: String) -> String {
        """
        framework module \(typePrefix) {
            umbrella header "\(typePrefix).h"
            export *
            module * { export * }
        }
        """
    }

    private static func makeStarterMultiTargetContentViewSwift(typePrefix: String, appName: String) -> String {
        """
        import SwiftUI

        struct ContentView: View {
            @State private var statusMessage = \(typePrefix)ModuleBridge.bannerText

            var body: some View {
                NavigationStack {
                    VStack(spacing: 16) {
                        Image(systemName: "square.stack.3d.up.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(.tint)
                        Text("\(appName)")
                            .font(.title.bold())
                        Text(statusMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Ping Module Helper") {
                            statusMessage = \(typePrefix)ModuleBridge.statusSnapshot()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding()
                    .navigationTitle("\(appName)")
                }
            }
        }
        """
    }

    private static func makeStarterMultiTargetModuleHelperSwift(typePrefix: String, appName: String) -> String {
        """
        //
        //  ModuleBridge.swift
        //  \(appName) (Shared App + Module Helper)
        //

        import Foundation

        public enum \(typePrefix)ModuleBridge: Sendable {
            public static let bannerText = "\(appName) App + Module Helper ready"

            public static func statusSnapshot() -> String {
                let bundleId = Bundle.main.bundleIdentifier ?? "unknown"
                return "Active in \\(bundleId) at \\(ISO8601DateFormatter().string(from: Date()))"
            }
        }

        @_cdecl("LCModuleInitialize")
        public func LCModuleInitialize() {
            NSLog("[\\(Bundle.main.bundleIdentifier ?? "unknown")] \(appName) module helper initialized.")
        }
        """
    }
}

// MARK: - Tool Registry & Execution Engine

enum LCAgentToolRegistry {
    private static let maxReadFileBytes = 2 * 1024 * 1024
    private static let maxGrepFileBytes = 1024 * 1024
    private static let maxToolOutputChars = 28_000
    private static let maxAppleDocsBytes = 8 * 1024

    // MARK: - Tool Definitions (All LiveContainer-Native Tools)

    static let allDefinitions: [LCAgentToolDefinition] = ([
        // 1. Workspace / Project (8 tools)
        LCAgentToolDefinition(
            name: "list_projects",
            description: "List all SwiftUI Studio projects stored in LiveContainer.",
            inputSchema: schema(properties: [:], required: [])
        ),
        LCAgentToolDefinition(
            name: "create_project",
            description: "Create a new Studio project using iOS or multi-language templates: SwiftUI app ('swiftui', 'tabbed'), UIKit app ('uikit'), LiveContainer Module dylib ('module_dylib' Swift, 'module_dylib_objc' ObjC, 'module_dylib_c' C), dynamic Framework ('framework'), App + Module helper ('multi_target'), Python ('python_app', 'python_fastapi'), or Web/Node ('node_ts', 'react_vite', 'nextjs', 'webapp_static').",
            inputSchema: schema(
                properties: [
                    "name": prop("string", "Display name for the new project."),
                    "bundle_identifier": prop("string", "Optional bundle identifier (e.g., com.example.myapp)."),
                    "template": .object([
                        "type": .string("string"),
                        "enum": .array([
                            .string("swiftui"),
                            .string("tabbed"),
                            .string("uikit"),
                            .string("module_dylib"),
                            .string("module_dylib_objc"),
                            .string("module_dylib_c"),
                            .string("framework"),
                            .string("multi_target"),
                            .string("python_app"),
                            .string("python_fastapi"),
                            .string("node_ts"),
                            .string("react_vite"),
                            .string("nextjs"),
                            .string("webapp_static")
                        ]),
                        "description": .string("Starter template (default 'swiftui').")
                    ]),
                    "sdk_version": prop("string", "Optional target iOS SDK version (defaults to default installed SDK or '27.2')."),
                    "minimum_ios_version": prop("string", "Optional minimum iOS deployment target (default '17.0').")
                ],
                required: ["name"]
            )
        ),
        LCAgentToolDefinition(
            name: "list_files",
            description: "List relative file paths inside a Studio project.",
            inputSchema: schema(
                properties: [
                    "project_id": prop("string", "Optional project ID (defaults to active project)."),
                    "prefix": prop("string", "Optional relative directory prefix filter (e.g., 'Sources/').")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "read_file",
            description: "Read a UTF-8 text file from a Studio project with 1-based line numbers.",
            inputSchema: schema(
                properties: [
                    "path": prop("string", "Relative file path inside the project (e.g., 'Sources/ContentView.swift')."),
                    "project_id": prop("string", "Optional project ID (defaults to active project)."),
                    "start_line": prop("integer", "Optional 1-based starting line number (default 1)."),
                    "end_line": prop("integer", "Optional 1-based inclusive ending line number."),
                    "max_lines": prop("integer", "Maximum number of lines to return (default 300, max 600).")
                ],
                required: ["path"]
            )
        ),
        LCAgentToolDefinition(
            name: "write_file",
            description: "Create or overwrite a UTF-8 file inside a Studio project and return a unified diff.",
            inputSchema: schema(
                properties: [
                    "path": prop("string", "Relative file path inside the project."),
                    "content": prop("string", "Full UTF-8 file contents to write."),
                    "project_id": prop("string", "Optional project ID (defaults to active project).")
                ],
                required: ["path", "content"]
            )
        ),
        LCAgentToolDefinition(
            name: "edit_file",
            description: "Perform an exact all-or-nothing search-and-replace edit in a project file and return a unified diff. Fails if old_text is missing or ambiguous unless replace_all is true.",
            inputSchema: schema(
                properties: [
                    "path": prop("string", "Relative file path inside the project."),
                    "old_text": prop("string", "Exact existing text to replace."),
                    "new_text": prop("string", "Replacement text."),
                    "replace_all": prop("boolean", "Replace all occurrences when true (default false requires a unique match)."),
                    "project_id": prop("string", "Optional project ID (defaults to active project).")
                ],
                required: ["path", "old_text", "new_text"]
            )
        ),
        LCAgentToolDefinition(
            name: "delete_file",
            description: "Delete a regular file inside a Studio project (cannot delete project.json).",
            inputSchema: schema(
                properties: [
                    "path": prop("string", "Relative file path to delete."),
                    "project_id": prop("string", "Optional project ID (defaults to active project).")
                ],
                required: ["path"]
            )
        ),
        LCAgentToolDefinition(
            name: "grep_files",
            description: "Search across text files in a Studio project using literal substring or regular expression matching (capped at 50 matches).",
            inputSchema: schema(
                properties: [
                    "pattern": prop("string", "Substring or regex pattern to search for."),
                    "project_id": prop("string", "Optional project ID (defaults to active project)."),
                    "path_prefix": prop("string", "Optional relative path prefix filter."),
                    "is_regex": prop("boolean", "Interpret pattern as regular expression when true (default false)."),
                    "case_sensitive": prop("boolean", "Match case-sensitively when true (default false)."),
                    "max_results": prop("integer", "Maximum matches to return (default 50, max 50).")
                ],
                required: ["pattern"]
            )
        ),

        // 2. LiveContainer Apps, Forensic Inspection & Multitask (4 tools)
        LCAgentToolDefinition(
            name: "list_installed_apps",
            description: "List apps installed in LiveContainer with display name, bundle ID, version, running status, containers, and cached update/source/module metadata.",
            inputSchema: schema(
                properties: [
                    "query": prop("string", "Optional case-insensitive filter on name or bundle ID."),
                    "include_hidden": prop("boolean", "Include unlocked hidden apps when true (default false).")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "app_list_files",
            description: "List files and directories inside an installed app's .app bundle or data container, or LiveContainer's Documents, App Group, or host bundle roots. Read-only and strictly sandboxed.",
            inputSchema: schema(
                properties: [
                    "bundle_id": prop("string", "Bundle identifier or folder name of the installed app (required only for 'bundle'/'data' if name is omitted)."),
                    "name": prop("string", "Display name of the installed app (used if bundle_id is omitted)."),
                    "scope": .object([
                        "type": .string("string"),
                        "enum": .array([.string("bundle"), .string("data"), .string("documents"), .string("app_group"), .string("host_bundle")]),
                        "description": .string("Inspection root: 'bundle' (default, .app bundle), 'data' (app data container), 'documents' (LiveContainer Documents), 'app_group' (shared App Group LiveContainer folder), or 'host_bundle' (LiveContainer.app). bundle_id/name are not required for 'documents', 'app_group', or 'host_bundle'.")
                    ]),
                    "container_folder_name": prop("string", "Optional data container folder name or display name when scope='data' (defaults to the active container)."),
                    "path": prop("string", "Optional relative subdirectory inside the selected root (default '')."),
                    "max_results": prop("integer", "Maximum entries to return (default 120, max 300).")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "app_read_file",
            description: "Safely read a file from an installed app's .app bundle or data container, or LiveContainer's Documents, App Group, or host bundle. Supports paginated hex dumps (hex_offset/hex_length), decodes binary plists/.strings/.mobileprovision to XML, scrubs secrets, and blocks raw signing credential files (e.g. .p12, pass.txt) in host scopes.",
            inputSchema: schema(
                properties: [
                    "bundle_id": prop("string", "Bundle identifier or folder name of the installed app (required only for 'bundle'/'data' if name is omitted)."),
                    "name": prop("string", "Display name of the installed app (used if bundle_id is omitted)."),
                    "scope": .object([
                        "type": .string("string"),
                        "enum": .array([.string("bundle"), .string("data"), .string("documents"), .string("app_group"), .string("host_bundle")]),
                        "description": .string("Inspection root: 'bundle' (default, .app bundle), 'data' (app data container), 'documents' (LiveContainer Documents), 'app_group' (shared App Group LiveContainer folder), or 'host_bundle' (LiveContainer.app). bundle_id/name are not required for 'documents', 'app_group', or 'host_bundle'.")
                    ]),
                    "container_folder_name": prop("string", "Optional data container folder name or display name when scope='data' (defaults to the active container)."),
                    "path": prop("string", "Relative file path inside the selected root (e.g., 'Info.plist', 'Library/Preferences/com.example.plist')."),
                    "start_line": prop("integer", "1-based starting line number (default 1)."),
                    "line_count": prop("integer", "Maximum lines to return (default 150, max 300)."),
                    "hex_offset": prop("integer", "Optional byte offset (>= 0) to read a raw hex + ASCII dump instead of text/plist decoding."),
                    "hex_length": prop("integer", "Optional byte count for hex dump (default 512, max 4096; enables hex mode when set without hex_offset).")
                ],
                required: ["path"]
            )
        ),
        LCAgentLiveContainerTools.openAppDebugStudioDefinition,

        // 3. Live LCDebugAgent Runtime Inspection & QA Driving (7 tools)
        LCAgentToolDefinition(
            name: "debug_status",
            description: "Read live telemetry from the connected Debug Studio guest app (PID, port, CPU%, RAM MB, FPS, threads, JIT status, error counts).",
            inputSchema: schema(properties: [:], required: [])
        ),
        LCAgentToolDefinition(
            name: "debug_read_logs",
            description: "Read recent console logs from the connected Debug Studio session (limit capped at 100).",
            inputSchema: schema(
                properties: [
                    "stream": prop("string", "Filter stream: 'all', 'stdio', 'nslog', 'oslog', 'webview', or 'errors'."),
                    "query": prop("string", "Optional case-insensitive substring filter."),
                    "limit": prop("integer", "Maximum recent log entries to return (default 50, max 100).")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "debug_read_network",
            description: "Read recent captured HTTP/WebSocket transactions from the connected Debug Studio session.",
            inputSchema: schema(
                properties: [
                    "host": prop("string", "Optional host substring filter."),
                    "method": prop("string", "Optional HTTP method filter (e.g., GET, POST)."),
                    "status": prop("string", "Optional status filter: 'all', '2xx', '3xx', '4xx', '5xx', 'errors', 'inflight', or exact numeric code."),
                    "query": prop("string", "Optional URL/mime/GraphQL substring filter."),
                    "limit": prop("integer", "Maximum transactions to return (default 30, max 100).")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "debug_capture_screenshot",
            description: "Capture a live screenshot and 0-based accessibility element list from the guest app in Debug Studio.",
            inputSchema: schema(
                properties: [
                    "include_tree": prop("boolean", "Include 0-based accessibility elements (default true)."),
                    "include_image": prop("boolean", "Include the rendered screenshot image (default true; false returns tree only)."),
                    "format": .object([
                        "type": .string("string"),
                        "enum": .array([.string("jpeg"), .string("png")]),
                        "description": .string("Image format: 'jpeg' (default) or 'png'.")
                    ]),
                    "max_width": prop("integer", "Maximum image width in pixels: 0 for native 1px/pt (default), or 240-1080.")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "debug_drive_ui",
            description: "Execute automated UI actions inside the guest app connected to Debug Studio ('tap', 'tap_xy', 'scroll', 'type', 'enter', 'back', 'wait').",
            inputSchema: schema(
                properties: [
                    "steps": .object([
                        "type": .string("array"),
                        "description": .string("Ordered UI steps to perform (max 25)."),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "action": .object([
                                    "type": .string("string"),
                                    "enum": .array([
                                        .string("tap"),
                                        .string("tap_xy"),
                                        .string("scroll"),
                                        .string("type"),
                                        .string("enter"),
                                        .string("back"),
                                        .string("wait")
                                    ]),
                                    "description": .string("Action to execute.")
                                ]),
                                "index": prop("integer", "0-based element index from debug_capture_screenshot."),
                                "label": prop("string", "Accessibility label or identifier target."),
                                "text": prop("string", "Text to type for 'type' action."),
                                "clear": prop("boolean", "Clear existing text before typing for 'type' action."),
                                "x": prop("number", "Horizontal coordinate for 'tap_xy' (window points, or 0-1000 for Gemini)."),
                                "y": prop("number", "Vertical coordinate for 'tap_xy' (window points, or 0-1000 for Gemini)."),
                                "direction": prop("string", "Scroll direction: 'up', 'down', 'left', or 'right'."),
                                "ms": prop("integer", "Wait duration in milliseconds for 'wait' action (0-10000).")
                            ]),
                            "required": .array([.string("action")])
                        ])
                    ]),
                    "confirm_risky": prop("boolean", "Set true after user confirmation to execute taps or enter flagged by the risk gate (default false)."),
                    "settle": prop("boolean", "Wait for the accessibility tree to stabilize before returning (default true)."),
                    "strict_trust": prop("boolean", "Stop a multi-step batch once an action may change screen layout (default true).")
                ],
                required: ["steps"]
            )
        ),
        LCAgentToolDefinition(
            name: "debug_view_hierarchy",
            description: "Capture and summarize the live UIWindow/UIView hierarchy from the guest app in Debug Studio.",
            inputSchema: schema(
                properties: [
                    "max_depth": prop("integer", "Maximum tree depth to format (default 8, max 20)."),
                    "include_hidden": prop("boolean", "Include hidden views when true (default false).")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "debug_read_tests",
            description: "Fetch recorded in-app test events from the guest Debug Agent (/api/tests).",
            inputSchema: schema(properties: [:], required: [])
        ),

        // 4. Organized Binary Dump Manager (8 tools)
        LCAgentToolDefinition(
            name: "dump_create_from_app",
            description: "Statically create a permanent Organized Binary Dump on disk for an installed LiveContainer app or a local .ipa/.tipa/.app/Mach-O (ObjC headers with // IMP, Swift types, LC_FUNCTION_STARTS, symbols, entitlements, dylibs, categorized strings, and SQLite FTS5 search index). Runs completely offline with zero runtime execution.",
            inputSchema: schema(
                properties: [
                    "bundle_id": prop("string", "Bundle identifier or folder name of the installed app."),
                    "name": prop("string", "Display name of the installed app (used if bundle_id is omitted)."),
                    "source_path": prop("string", "Optional allowed local path to an .ipa, .tipa, .app, or Mach-O binary inside Documents/, Modules/, StudioProjects/, AppGroup/, or tmp/."),
                    "profile": .object([
                        "type": .string("string"),
                        "enum": .array([.string("quick_triage"), .string("standard"), .string("full_bundle")]),
                        "description": .string("Dump profile: 'quick_triage' (fastest overview/entitlements/dylibs), 'standard' (default, main binary headers/Swift/symbols/strings), or 'full_bundle' (main + embedded frameworks/plugins/dylibs). Overrides include_embedded_frameworks.")
                    ]),
                    "include_embedded_frameworks": prop("boolean", "Legacy shorthand: when true and profile is omitted, uses 'full_bundle'; default false uses 'standard'."),
                    "preserve_notes_from": prop("string", "Optional existing dump ID, display name, or bundle ID whose notes/ files should be copied into the new dump.")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "dumps_list",
            description: "List persistent Binary Inspector dumps available in LiveContainer.",
            inputSchema: schema(
                properties: [
                    "query": prop("string", "Optional filter on display name, bundle ID, or dump ID.")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "dump_summary",
            description: "Read manifest metadata and SUMMARY.md for a saved binary dump.",
            inputSchema: schema(
                properties: [
                    "dump_id": prop("string", "Dump identifier from dumps_list.")
                ],
                required: ["dump_id"]
            )
        ),
        LCAgentToolDefinition(
            name: "dump_search",
            description: "Run paginated SQLite FTS5 search across a binary dump (ObjC classes, Swift types, symbols, strings, entitlements, dylibs).",
            inputSchema: schema(
                properties: [
                    "dump_id": prop("string", "Dump identifier."),
                    "query": prop("string", "Search query string."),
                    "scope": prop("string", "Scope: 'all', 'objc', 'swift', 'symbols', 'strings', 'entitlements', or 'dylibs'."),
                    "target_slug": prop("string", "Optional target binary slug from dump_summary."),
                    "limit": prop("integer", "Page size (default 30, max 100)."),
                    "offset": prop("integer", "Pagination offset (default 0).")
                ],
                required: ["dump_id", "query"]
            )
        ),
        LCAgentToolDefinition(
            name: "dump_read_file",
            description: "Read a line range from any text artifact inside a binary dump (ObjC/Swift headers, metadata JSON, strings, notes).",
            inputSchema: schema(
                properties: [
                    "dump_id": prop("string", "Dump identifier."),
                    "relative_path": prop("string", "Relative file path inside the dump (e.g., from dump_search hits)."),
                    "start_line": prop("integer", "1-based starting line number (default 1)."),
                    "max_lines": prop("integer", "Maximum lines to read (default 200, max 400).")
                ],
                required: ["dump_id", "relative_path"]
            )
        ),
        LCAgentToolDefinition(
            name: "dump_diff",
            description: "Compute a structural diff between two binary dumps (added/removed ObjC classes, Swift types, entitlements, and dylibs).",
            inputSchema: schema(
                properties: [
                    "old_dump_id": prop("string", "Baseline/older dump identifier."),
                    "new_dump_id": prop("string", "Updated/newer dump identifier.")
                ],
                required: ["old_dump_id", "new_dump_id"]
            )
        ),
        LCAgentToolDefinition(
            name: "dump_write_note",
            description: "Write or append reverse-engineering research findings into a dump's notes directory (defaults to notes/findings.md) and merge structured address bookmarks into notes/re_bookmarks.json.",
            inputSchema: schema(
                properties: [
                    "dump_id": prop("string", "Dump identifier."),
                    "content": prop("string", "Markdown note content to save."),
                    "file_name": prop("string", "Optional note file name (default 'findings.md')."),
                    "append": prop("boolean", "Append to existing note when true (default true), or overwrite when false."),
                    "bookmarks": .object([
                        "type": .string("array"),
                        "description": .string("Optional structured RE address bookmarks to persist in notes/re_bookmarks.json."),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "label": prop("string", "Short bookmark label."),
                                "vmaddr": prop("string", "Hex virtual address (e.g. 0x10004a200)."),
                                "file_offset": prop("string", "Hex file offset."),
                                "symbol": prop("string", "Symbol or ObjC/Swift selector name."),
                                "macho_uuid": prop("string", "Mach-O LC_UUID."),
                                "note": prop("string", "Brief verification note.")
                            ])
                        ])
                    ])
                ],
                required: ["dump_id", "content"]
            )
        ),
        LCAgentToolDefinition(
            name: "dump_delete",
            description: "Permanently delete a saved binary dump from LiveContainer's Binary Inspector Dump Manager. Destructive action — requires confirm=true.",
            inputSchema: schema(
                properties: [
                    "dump_id": prop("string", "Dump identifier to delete (from dumps_list or dump_create_from_app)."),
                    "confirm": prop("boolean", "Must be true to permanently delete the binary dump.")
                ],
                required: ["dump_id", "confirm"]
            )
        ),

        // 5. Docs, Memory & Human-in-the-loop (4 tools)
        LCAgentToolDefinition(
            name: "apple_docs_lookup",
            description: "Fetch live Apple Developer DocC JSON documentation for a framework or symbol path (e.g., 'swiftui/view' or 'foundation/urlsession') and return a concise Markdown summary (max 8 KB).",
            inputSchema: schema(
                properties: [
                    "path": prop("string", "Apple documentation path (e.g., 'swiftui/navigationstack', 'backgroundtasks/bgcontinuedprocessingtaskrequest').")
                ],
                required: ["path"]
            )
        ),
        LCAgentToolDefinition(
            name: "update_project_notes",
            description: "Read, overwrite, or append to the active Studio project's persistent agent/notes.md memory file.",
            inputSchema: schema(
                properties: [
                    "action": prop("string", "One of 'read' (default), 'write', or 'append'."),
                    "content": prop("string", "Markdown text for 'write' or 'append'."),
                    "project_id": prop("string", "Optional project ID (defaults to active project).")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "ask_user",
            description: "Pause the agent turn and present 1 to 4 structured clarification question cards to the user.",
            inputSchema: schema(
                properties: [
                    "questions": .object([
                        "type": .string("array"),
                        "description": .string("Between 1 and 4 questions to ask the user."),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "id": prop("string", "Optional stable question identifier."),
                                "prompt": prop("string", "Clear question text for the user."),
                                "options": .object([
                                    "type": .string("array"),
                                    "items": .object(["type": .string("string")]),
                                    "description": .string("Optional quick-select choice labels.")
                                ]),
                                "allow_free_text": prop("boolean", "Allow custom typed answer in addition to options (default true).")
                            ]),
                            "required": .array([.string("prompt")])
                        ])
                    ])
                ],
                required: ["questions"]
            )
        )
    ] + [
        LCAgentToolSpilloverStore.toolDefinition,
        LCAgentToolsetRouter.toolDefinition,
        LCAgentFileManagerTools.toolDefinition,
        LCAgentSDKTools.toolDefinition,
        LCMCPClientManager.mcpManageToolDefinition,
        LCAgentImageGenTool.generateImageToolDefinition,
        LCAgentSkillManager.skillsManageToolDefinition,
        LCAgentMemoryManager.agentMemoryToolDefinition,
        LCAgentMemoryManager.agentSessionsToolDefinition
    ] + LCAgentSelfConfigTools.toolDefinitions
      + LCAgentLiveContainerTools.toolDefinitions
      + LCAgentBinaryPatchTools.toolDefinitions
      + LCAgentExtendedAppTools.toolDefinitions
      + LCAgentExtendedDevTools.toolDefinitions
      + LCAgentARM64RETools.toolDefinitions
      + LCAgentForensicsTools.toolDefinitions
      + LCAgentWebTools.toolDefinitions
      + LCAgentLinuxTools.toolDefinitions
      + LCAgentSignerTools.toolDefinitions
    ).map(LCAgentToolMetadata.classify(tool:))

    // MARK: - Execution Dispatcher

    static func execute(
        call: LCAgentToolCall,
        activeProjectId: String?,
        buildBridge: (any LCAgentBuildBridge)? = nil,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> LCAgentToolExecutionOutcome {
        let args = call.decodedArguments() ?? [:]

        switch call.name {
        // Workspace / Project
        case "list_projects":
            return executeListProjects(activeProjectId: activeProjectId)
        case "create_project":
            return executeCreateProject(args: args)
        case "list_files":
            return executeListFiles(args: args, activeProjectId: activeProjectId)
        case "read_file":
            return executeReadFile(args: args, activeProjectId: activeProjectId)
        case "write_file":
            return executeWriteFile(args: args, activeProjectId: activeProjectId)
        case "edit_file":
            return executeEditFile(args: args, activeProjectId: activeProjectId)
        case "delete_file":
            return executeDeleteFile(args: args, activeProjectId: activeProjectId)
        case "grep_files":
            return executeGrepFiles(args: args, activeProjectId: activeProjectId)

        // LiveContainer Apps, Forensic Inspection & Multitask
        case "list_installed_apps":
            return await executeListInstalledApps(args: args)
        case "app_list_files":
            return await executeAppListFiles(args: args)
        case "app_read_file":
            return await executeAppReadFile(args: args)
        case "open_app_debug_studio":
            return await LCAgentLiveContainerTools.executeOpenAppDebugStudio(args: args, progressHandler: progressHandler)

        // Live LCDebugAgent Runtime Inspection & QA Driving
        case "debug_status":
            return await executeDebugStatus()
        case "debug_read_logs":
            return await executeDebugReadLogs(args: args)
        case "debug_read_network":
            return await executeDebugReadNetwork(args: args)
        case "debug_capture_screenshot":
            return await executeDebugCaptureScreenshot(args: args)
        case "debug_drive_ui":
            return await executeDebugDriveUI(args: args)
        case "debug_view_hierarchy":
            return await executeDebugViewHierarchy(args: args)
        case "debug_read_tests":
            return await executeDebugReadTests()

        // Binary Dump Manager
        case "dump_create_from_app":
            return await executeDumpCreateFromApp(args: args, progressHandler: progressHandler)
        case "dumps_list":
            return await executeDumpsList(args: args)
        case "dump_summary":
            return await executeDumpSummary(args: args)
        case "dump_search":
            return await executeDumpSearch(args: args)
        case "dump_read_file":
            return await executeDumpReadFile(args: args)
        case "dump_diff":
            return await executeDumpDiff(args: args)
        case "dump_write_note":
            return await executeDumpWriteNote(args: args)
        case "dump_delete":
            return await executeDumpDelete(args: args)

        // Docs, Memory & Human-in-the-loop
        case "apple_docs_lookup":
            return await executeAppleDocsLookup(args: args)
        case "update_project_notes":
            return executeUpdateProjectNotes(args: args, activeProjectId: activeProjectId)
        case "ask_user":
            return executeAskUser(args: args)
        case "sdk_manage":
            return await LCAgentSDKTools.execute(
                args: args,
                progressHandler: progressHandler
            )
        case "web_search", "web_fetch", "github_search", "download_file":
            if let webOutcome = await LCAgentWebTools.execute(
                toolCall: call,
                progressHandler: progressHandler
            ) {
                return webOutcome
            }
            return LCAgentToolExecutionOutcome(
                content: "Unknown web tool '\(call.name)'.",
                isError: true
            )
        case "linux_os_manage", "linux_exec", "linux_fs", "linux_browser", "github_manage":
            if let linuxOutcome = await LCAgentLinuxTools.execute(
                toolCall: call,
                progressHandler: progressHandler
            ) {
                return linuxOutcome
            }
            return LCAgentToolExecutionOutcome(
                content: "Unknown Linux/GitHub tool '\(call.name)'.",
                isError: true
            )
        case "account_manage", "signer_manage":
            if let signerOutcome = await LCAgentSignerTools.execute(
                toolCall: call,
                progressHandler: progressHandler
            ) {
                return signerOutcome
            }
            return LCAgentToolExecutionOutcome(
                content: "Unknown SelfSigner tool '\(call.name)'.",
                isError: true
            )

        // Core Engine Meta-Tools, Self-Config, Image Gen, Skills, Memory & File Manager
        case "read_tool_output":
            return await LCAgentToolSpilloverStore.execute(toolCall: call)
        case "load_toolset":
            return LCAgentToolExecutionOutcome(
                content: "load_toolset must be handled by the active agent session manager.",
                isError: true
            )
        case "agent_settings":
            if let settingsOutcome = await LCAgentSelfConfigTools.execute(toolCall: call) {
                return settingsOutcome
            }
            return LCAgentToolExecutionOutcome(
                content: "Unknown agent settings tool '\(call.name)'.",
                isError: true
            )
        case "generate_image":
            if let imageOutcome = await LCAgentImageGenTool.execute(toolCall: call) {
                return imageOutcome
            }
            return LCAgentToolExecutionOutcome(
                content: "Unknown image generation tool '\(call.name)'.",
                isError: true
            )
        case "skills_manage":
            let projectRoot = activeProjectId.map { LCStudioProjectStore.projectDirectory(id: $0) }
            return await LCAgentSkillManager.shared.executeSkillsManage(
                args: args,
                projectRoot: projectRoot
            )
        case "agent_memory":
            let isIncognito = await MainActor.run { LCAgentSessionManager.shared.isIncognito }
            return await LCAgentMemoryManager.shared.executeAgentMemory(
                args: args,
                activeProjectId: activeProjectId,
                isIncognito: isIncognito
            )
        case "agent_sessions":
            let activeSessionId = await MainActor.run { LCAgentSessionManager.shared.currentThread.id }
            let sessionsDir = LCPath.agentDataPath.appendingPathComponent("sessions", isDirectory: true)
            return await LCAgentMemoryManager.shared.executeAgentSessions(
                args: args,
                sessionsDirectory: sessionsDir,
                activeSessionId: activeSessionId
            )
        case "lc_file_manager":
            return await LCAgentFileManagerTools.execute(args: args, activeProjectId: activeProjectId)

        default:
            if let liveContainerOutcome = await LCAgentLiveContainerTools.execute(
                toolCall: call,
                progressHandler: progressHandler
            ) {
                return liveContainerOutcome
            }
            if let binaryPatchOutcome = await LCAgentBinaryPatchTools.execute(
                toolCall: call,
                progressHandler: progressHandler
            ) {
                return binaryPatchOutcome
            }
            if let extendedAppOutcome = await LCAgentExtendedAppTools.execute(
                toolCall: call,
                progressHandler: progressHandler
            ) {
                return extendedAppOutcome
            }
            if let extendedDevOutcome = await LCAgentExtendedDevTools.execute(
                toolCall: call,
                activeProjectId: activeProjectId,
                progressHandler: progressHandler
            ) {
                return extendedDevOutcome
            }
            if let arm64Outcome = await LCAgentARM64RETools.execute(
                toolCall: call,
                progressHandler: progressHandler
            ) {
                return arm64Outcome
            }
            if let forensicsOutcome = await LCAgentForensicsTools.execute(
                toolCall: call,
                progressHandler: progressHandler
            ) {
                return forensicsOutcome
            }
            return LCAgentToolExecutionOutcome(
                content: "Unknown tool '\(call.name)'.",
                isError: true
            )
        }
    }

    // MARK: - Workspace / Project Tool Implementations

    private enum ProjectIdResolution {
        case resolved(String)
        case failure(LCAgentToolExecutionOutcome)
    }

    private static func resolveProjectId(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> ProjectIdResolution {
        if let explicit = args["project_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return .resolved(explicit)
        }
        if let active = activeProjectId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !active.isEmpty {
            return .resolved(active)
        }
        return .failure(LCAgentToolExecutionOutcome(
            content: "No active Studio project is selected. Call list_projects or create_project first, or pass project_id explicitly.",
            isError: true
        ))
    }

    private static func executeListProjects(activeProjectId: String?) -> LCAgentToolExecutionOutcome {
        let projects = LCStudioProjectStore.listProjects()
        if projects.isEmpty {
            return LCAgentToolExecutionOutcome(
                content: "No Studio projects exist yet. Use create_project to scaffold a new SwiftUI project."
            )
        }
        var lines: [String] = ["Found \(projects.count) Studio project(s):"]
        for project in projects {
            let marker = (project.id == activeProjectId) ? " [ACTIVE]" : ""
            let files = LCStudioProjectStore.listRelativeFiles(projectId: project.id)
            lines.append(
                "- \(project.name)\(marker) | id=\(project.id) | bundleId=\(project.bundleIdentifier) | sdk=\(project.sdkVersion) (min iOS \(project.minimumIOSVersion)) | files=\(files.count)"
            )
        }
        return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
    }

    private static func executeCreateProject(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        guard let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'name'.", isError: true)
        }
        let bundleId = args["bundle_identifier"]?.stringValue
        let template = args["template"]?.stringValue ?? "swiftui"
        let sdkVersion = args["sdk_version"]?.stringValue
        let minIOSVersion = args["minimum_ios_version"]?.stringValue
        let canonicalTemplate = LCStudioProjectStore.normalizeTemplateName(template)
        let targetTypeLabel: String
        if let multiLangTarget = LCStudioMultiLangTemplates.targetType(for: canonicalTemplate) {
            targetTypeLabel = multiLangTarget.rawValue
        } else {
            switch canonicalTemplate {
            case "module_dylib", "module_dylib_objc", "module_dylib_c":
                targetTypeLabel = "module_dylib"
            case "framework":
                targetTypeLabel = "framework"
            default:
                targetTypeLabel = "app"
            }
        }
        do {
            let project = try LCStudioProjectStore.createProject(
                name: name,
                bundleIdentifier: bundleId,
                template: canonicalTemplate,
                sdkVersion: sdkVersion,
                minimumIOSVersion: minIOSVersion
            )
            let files = LCStudioProjectStore.listRelativeFiles(projectId: project.id)
            let summary = """
            Created Studio project '\(project.name)'.
            - id: \(project.id)
            - bundleIdentifier: \(project.bundleIdentifier)
            - template: \(canonicalTemplate)
            - targetType: \(targetTypeLabel)
            - sdkVersion: \(project.sdkVersion) (min iOS \(project.minimumIOSVersion))
            - files:
            \(files.map { "  - \($0)" }.joined(separator: "\n"))
            """
            return LCAgentToolExecutionOutcome(content: summary)
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    private static func executeListFiles(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard LCStudioProjectStore.loadProject(id: projectId) != nil ||
              FileManager.default.fileExists(atPath: LCStudioProjectStore.projectDirectory(id: projectId).path) else {
            return LCAgentToolExecutionOutcome(content: "Studio project '\(projectId)' not found.", isError: true)
        }

        let prefix = args["prefix"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var files = LCStudioProjectStore.listRelativeFiles(projectId: projectId)
        if !prefix.isEmpty {
            files = files.filter { $0.hasPrefix(prefix) }
        }
        if files.isEmpty {
            return LCAgentToolExecutionOutcome(content: "No files found in project '\(projectId)'\(prefix.isEmpty ? "" : " under '\(prefix)'").")
        }

        let cap = 500
        let shown = files.prefix(cap)
        var out = "Project '\(projectId)' files (\(files.count)):\n" + shown.joined(separator: "\n")
        if files.count > cap {
            out += "\n… (\(files.count - cap) more files omitted)"
        }
        return LCAgentToolExecutionOutcome(content: out)
    }

    private static func executeReadFile(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let relPath = args["path"]?.stringValue, !relPath.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'path'.", isError: true)
        }

        do {
            let fileURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relPath)
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fileURL.path, isDirectory: &isDir) else {
                return LCAgentToolExecutionOutcome(content: "File not found: '\(relPath)'.", isError: true)
            }
            guard !isDir.boolValue else {
                return LCAgentToolExecutionOutcome(content: "'\(relPath)' is a directory, not a file. Use list_files instead.", isError: true)
            }

            let attrs = try fm.attributesOfItem(atPath: fileURL.path)
            let fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
            if fileSize > maxReadFileBytes {
                return LCAgentToolExecutionOutcome(
                    content: "File '\(relPath)' is \(fileSize) bytes (exceeds 2 MB text read limit).",
                    isError: true
                )
            }

            let data = try Data(contentsOf: fileURL)
            guard let text = String(data: data, encoding: .utf8) else {
                return LCAgentToolExecutionOutcome(
                    content: "File '\(relPath)' is not valid UTF-8 text (\(data.count) bytes).",
                    isError: true
                )
            }

            let allLines = text.replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init)
            let totalLines = allLines.count
            let startLine = max(1, args["start_line"]?.intValue ?? 1)
            let requestedMax = min(max(1, args["max_lines"]?.intValue ?? 300), 600)
            let endLine: Int
            if let explicitEnd = args["end_line"]?.intValue {
                endLine = min(totalLines, max(startLine, min(explicitEnd, startLine + 600 - 1)))
            } else {
                endLine = min(totalLines, startLine + requestedMax - 1)
            }

            if startLine > totalLines {
                return LCAgentToolExecutionOutcome(
                    content: "File '\(relPath)' has only \(totalLines) line(s); start_line \(startLine) is past EOF."
                )
            }

            var rendered: [String] = ["File: \(relPath) (lines \(startLine)-\(endLine) of \(totalLines))"]
            rendered.reserveCapacity(endLine - startLine + 2)
            for lineNo in startLine...endLine {
                rendered.append(String(format: "%4d | %@", lineNo, allLines[lineNo - 1]))
            }
            if endLine < totalLines {
                rendered.append("… (\(totalLines - endLine) more line(s) remaining; call read_file with start_line=\(endLine + 1))")
            }

            return LCAgentToolExecutionOutcome(content: truncateOutput(rendered.joined(separator: "\n")))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    private static func executeWriteFile(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let relPath = args["path"]?.stringValue, !relPath.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'path'.", isError: true)
        }
        guard let newContent = args["content"]?.stringValue else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'content'.", isError: true)
        }

        do {
            let fileURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relPath)
            let fm = FileManager.default
            var isDir: ObjCBool = false
            let existed = fm.fileExists(atPath: fileURL.path, isDirectory: &isDir)
            if existed && isDir.boolValue {
                return LCAgentToolExecutionOutcome(content: "Cannot overwrite directory '\(relPath)' as a file.", isError: true)
            }

            let oldContent: String
            if existed, let existingData = try? Data(contentsOf: fileURL),
               let existingText = String(data: existingData, encoding: .utf8) {
                oldContent = existingText
            } else {
                oldContent = ""
            }

            let parentDir = fileURL.deletingLastPathComponent()
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

            // Re-verify resolved path after parent directory creation.
            let verifiedURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relPath)
            try newContent.write(to: verifiedURL, atomically: true, encoding: .utf8)
            LCStudioProjectStore.touchProjectUpdatedAt(id: projectId)

            let diff = LCAgentCheckpointStore.computeUnifiedDiff(
                oldText: oldContent,
                newText: newContent,
                filePath: relPath
            )
            let actionWord = existed ? "Updated" : "Created"
            var body = "\(actionWord) '\(relPath)' (+\(diff.addedLines) / -\(diff.removedLines) lines)."
            if !diff.diffPreview.isEmpty {
                body += "\n\n```diff\n\(diff.diffPreview)\n```"
            }
            return LCAgentToolExecutionOutcome(content: body, fileChange: diff)
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    private static func executeEditFile(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let relPath = args["path"]?.stringValue, !relPath.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'path'.", isError: true)
        }
        guard let oldText = args["old_text"]?.stringValue, !oldText.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing or empty required parameter 'old_text'.", isError: true)
        }
        guard let newText = args["new_text"]?.stringValue else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'new_text'.", isError: true)
        }
        let replaceAll = args["replace_all"]?.boolValue ?? false

        do {
            let fileURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relPath)
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue else {
                return LCAgentToolExecutionOutcome(content: "File not found: '\(relPath)'.", isError: true)
            }

            let data = try Data(contentsOf: fileURL)
            guard let original = String(data: data, encoding: .utf8) else {
                return LCAgentToolExecutionOutcome(content: "File '\(relPath)' is not valid UTF-8 text.", isError: true)
            }

            let matchRanges = findExactRanges(of: oldText, in: original)
            if matchRanges.isEmpty {
                let lineCount = original.split(separator: "\n", omittingEmptySubsequences: false).count
                return LCAgentToolExecutionOutcome(
                    content: "Edit aborted (all-or-nothing): 'old_text' was not found in '\(relPath)' (\(lineCount) lines). Use read_file to inspect exact text and indentation.",
                    isError: true
                )
            }
            if matchRanges.count > 1 && !replaceAll {
                return LCAgentToolExecutionOutcome(
                    content: "Edit aborted (all-or-nothing): 'old_text' matched \(matchRanges.count) locations in '\(relPath)'. Include more surrounding lines to make it unique, or pass replace_all: true.",
                    isError: true
                )
            }

            let updated: String
            if replaceAll {
                updated = original.replacingOccurrences(of: oldText, with: newText)
            } else {
                var copy = original
                copy.replaceSubrange(matchRanges[0], with: newText)
                updated = copy
            }

            try updated.write(to: fileURL, atomically: true, encoding: .utf8)
            LCStudioProjectStore.touchProjectUpdatedAt(id: projectId)

            let diff = LCAgentCheckpointStore.computeUnifiedDiff(
                oldText: original,
                newText: updated,
                filePath: relPath
            )
            var body = "Edited '\(relPath)' (\(replaceAll ? matchRanges.count : 1) replacement(s), +\(diff.addedLines) / -\(diff.removedLines) lines)."
            if !diff.diffPreview.isEmpty {
                body += "\n\n```diff\n\(diff.diffPreview)\n```"
            }
            return LCAgentToolExecutionOutcome(content: body, fileChange: diff)
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    private static func executeDeleteFile(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let relPath = args["path"]?.stringValue, !relPath.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'path'.", isError: true)
        }
        let normalized = relPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized == "project.json" {
            return LCAgentToolExecutionOutcome(
                content: "Refusing to delete 'project.json'. Delete the project through the project manager instead.",
                isError: true
            )
        }

        do {
            let fileURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: normalized)
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fileURL.path, isDirectory: &isDir) else {
                return LCAgentToolExecutionOutcome(content: "File not found: '\(normalized)'.", isError: true)
            }
            guard !isDir.boolValue else {
                return LCAgentToolExecutionOutcome(content: "Refusing to delete directory '\(normalized)'; specify a regular file path.", isError: true)
            }

            let oldText: String
            if let data = try? Data(contentsOf: fileURL),
               data.count <= 512 * 1024,
               let text = String(data: data, encoding: .utf8) {
                oldText = text
            } else {
                oldText = ""
            }

            try fm.removeItem(at: fileURL)
            LCStudioProjectStore.touchProjectUpdatedAt(id: projectId)

            let diff = LCAgentCheckpointStore.computeUnifiedDiff(
                oldText: oldText,
                newText: "",
                filePath: normalized
            )
            return LCAgentToolExecutionOutcome(
                content: "Deleted '\(normalized)' (-\(diff.removedLines) lines).",
                fileChange: diff
            )
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    private static func executeGrepFiles(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let pattern = args["pattern"]?.stringValue, !pattern.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'pattern'.", isError: true)
        }
        let isRegex = args["is_regex"]?.boolValue ?? false
        let caseSensitive = args["case_sensitive"]?.boolValue ?? false
        let pathPrefix = args["path_prefix"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let maxResults = min(max(1, args["max_results"]?.intValue ?? 50), 50)

        var regex: NSRegularExpression?
        if isRegex {
            let options: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
            do {
                regex = try NSRegularExpression(pattern: pattern, options: options)
            } catch {
                return LCAgentToolExecutionOutcome(
                    content: "Invalid regular expression '\(pattern)': \(error.localizedDescription)",
                    isError: true
                )
            }
        }

        var files = LCStudioProjectStore.listRelativeFiles(projectId: projectId)
        if !pathPrefix.isEmpty {
            files = files.filter { $0.hasPrefix(pathPrefix) }
        }

        var matches: [String] = []
        matches.reserveCapacity(maxResults)
        var reachedCap = false
        let fm = FileManager.default

        for relPath in files {
            guard let fileURL = try? LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relPath),
                  let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                  let fileSize = (attrs[.size] as? NSNumber)?.intValue,
                  fileSize <= maxGrepFileBytes,
                  let data = try? Data(contentsOf: fileURL),
                  let text = String(data: data, encoding: .utf8) else {
                continue
            }

            let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: false)
            for (idx, lineSub) in lines.enumerated() {
                let line = String(lineSub)
                let matched: Bool
                if let regex {
                    let range = NSRange(line.startIndex..<line.endIndex, in: line)
                    matched = regex.firstMatch(in: line, options: [], range: range) != nil
                } else if caseSensitive {
                    matched = line.contains(pattern)
                } else {
                    matched = line.localizedCaseInsensitiveContains(pattern)
                }

                if matched {
                    let clippedLine = line.count > 220 ? String(line.prefix(220)) + "…" : line
                    matches.append("\(relPath):\(idx + 1): \(clippedLine)")
                    if matches.count >= maxResults {
                        reachedCap = true
                        break
                    }
                }
            }
            if reachedCap { break }
        }

        if matches.isEmpty {
            return LCAgentToolExecutionOutcome(content: "No matches found for '\(pattern)' in project '\(projectId)'.")
        }

        var output = "Found \(matches.count) match(es)\(reachedCap ? " (capped at \(maxResults))" : ""):\n"
        output += matches.joined(separator: "\n")
        return LCAgentToolExecutionOutcome(content: truncateOutput(output))
    }

    // MARK: - LiveContainer Apps & Multitask Tool Implementations

    @MainActor
    private static func executeListInstalledApps(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let query = args["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let includeHidden = args["include_hidden"]?.boolValue ?? false

        let sourcesVM = AltStoreSourcesViewModel.shared
        await sourcesVM.ensureSourcesLoaded(refreshIfNeeded: false)

        let model = DataManager.shared.model
        var seenVisible = Set<ObjectIdentifier>()
        var visibleApps: [LCAppModel] = []
        for app in model.apps where seenVisible.insert(ObjectIdentifier(app)).inserted {
            visibleApps.append(app)
        }
        for app in model.arm32EmuApps where seenVisible.insert(ObjectIdentifier(app)).inserted {
            visibleApps.append(app)
        }

        var seenHidden = seenVisible
        var hiddenApps: [LCAppModel] = []
        for app in model.hiddenApps where seenHidden.insert(ObjectIdentifier(app)).inserted {
            hiddenApps.append(app)
        }

        let candidateApps = (includeHidden && model.isHiddenAppUnlocked)
            ? (visibleApps + hiddenApps)
            : visibleApps

        let filtered = candidateApps.filter { app in
            guard !query.isEmpty else { return true }
            return app.displayName.localizedCaseInsensitiveContains(query)
                || app.bundleIdentifier.localizedCaseInsensitiveContains(query)
                || (app.appInfo.relativeBundlePath?.localizedCaseInsensitiveContains(query) ?? false)
        }

        let totalInstalled = visibleApps.count + hiddenApps.count
        let configuredSources = sourcesVM.sources.count
        let loadedSources = sourcesVM.sources.filter { $0.source != nil }.count
        let updateCount = sourcesVM.availableUpdates.count
        let refreshNote = (configuredSources > 0 && loadedSources == 0)
            ? " (sources not refreshed yet — call sources_manage refresh/updates)"
            : ""
        let matchPart = query.isEmpty ? "" : " | matching '\(query)': \(filtered.count)"
        let header = "Installed apps: \(totalInstalled) (visible=\(visibleApps.count), hidden=\(hiddenApps.count)) | sources: \(loadedSources)/\(configuredSources) loaded | updates: \(updateCount)\(refreshNote)\(matchPart)"

        let lines = filtered.map { app -> String in
            let runningInMultitask = app.uiContainers.contains {
                MultitaskManager.isUsing(container: $0.folderName)
            }
            let isRunning = app.isAppRunning || runningInMultitask
            let isDebugOpen = (model.activeDebugApp === app)
            let containersDesc = app.uiContainers.map { container -> String in
                let sel = (container.folderName == app.uiSelectedContainer?.folderName) ? "*" : ""
                return "\(container.name)[\(container.folderName)]\(sel)"
            }.joined(separator: ", ")

            var parts: [String] = [
                "- \(app.displayName)",
                "bundleId=\(app.bundleIdentifier)",
                "version=\(app.version)",
                "isRunning=\(isRunning)",
                "debugStudioOpen=\(isDebugOpen)",
                "shared=\(app.uiIsShared)",
                "containers=[\(containersDesc)]"
            ]
            if let candidate = sourcesVM.updateCandidate(for: app) {
                parts.append("update=\(candidate.latestDisplayVersion)")
            }
            if let rawSource = app.appInfo.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawSource.isEmpty {
                let sourceLabel = URL(string: rawSource)?.host.flatMap { $0.isEmpty ? nil : $0 } ?? rawSource
                parts.append("source=\(sourceLabel)")
            }
            if let modules = (app.uiModuleFolder ?? app.appInfo.moduleFolder)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !modules.isEmpty {
                parts.append("modules=\(modules)")
            }
            if let ignored = app.appInfo.ignoredUpdateVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
               !ignored.isEmpty {
                parts.append("ignoredUpdate=\(ignored)")
            }
            if app.uiIsJITNeeded { parts.append("jit") }
            if app.uiAutoCleanCacheOnLaunch { parts.append("autoClean") }
            if app.uiIsLocked { parts.append("locked") }

            return parts.joined(separator: " | ")
        }

        if lines.isEmpty {
            let emptyLine = query.isEmpty
                ? "No visible installed apps found in LiveContainer."
                : "No installed apps matched query '\(query)'."
            return LCAgentToolExecutionOutcome(content: "\(header)\n\(emptyLine)")
        }
        return LCAgentToolExecutionOutcome(
            content: truncateOutput("\(header)\n" + lines.joined(separator: "\n"))
        )
    }

    private static func executeOpenAppDebugStudio(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let bundleId = args["bundle_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !bundleId.isEmpty || !name.isEmpty else {
            return LCAgentToolExecutionOutcome(
                content: "Provide either 'bundle_id' or 'name' to open an app in Debug Studio.",
                isError: true
            )
        }

        return await MainActor.run {
            let model = DataManager.shared.model
            guard let app = findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                let sample = model.apps.prefix(10).map { "\($0.displayName) (\($0.bundleIdentifier))" }.joined(separator: ", ")
                return LCAgentToolExecutionOutcome(
                    content: "Could not find installed app matching bundle_id='\(bundleId)' name='\(name)'. Available apps: \(sample)",
                    isError: true
                )
            }
            model.activeDebugApp = app
            return LCAgentToolExecutionOutcome(
                content: """
                Opening '\(app.displayName)' (\(app.bundleIdentifier)) in LCDebugStudioView.
                Wait a moment for LCDebugAgent to connect, then call `debug_status` (or `debug_read_logs`, `debug_read_network`, `debug_capture_screenshot`, `debug_view_hierarchy`, `debug_drive_ui` for live runtime inspection).
                Reminder: Static Mach-O reverse-engineering and bundle/container inspection do NOT require Debug Studio — `dump_create_from_app`, `app_list_files`, and `app_read_file` run completely offline even if the app detects debuggers, refuses to attach, or crashes on launch.
                """
            )
        }
    }

    @MainActor
    static func findInstalledApp(
        in model: SharedModel,
        bundleId: String,
        name: String
    ) -> LCAppModel? {
        var seen = Set<ObjectIdentifier>()
        var candidates: [LCAppModel] = []
        for app in model.apps {
            if seen.insert(ObjectIdentifier(app)).inserted {
                candidates.append(app)
            }
        }
        for app in model.arm32EmuApps {
            if seen.insert(ObjectIdentifier(app)).inserted {
                candidates.append(app)
            }
        }
        if model.isHiddenAppUnlocked {
            for app in model.hiddenApps {
                if seen.insert(ObjectIdentifier(app)).inserted {
                    candidates.append(app)
                }
            }
        }

        if !bundleId.isEmpty {
            if let exact = candidates.first(where: { $0.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame }) {
                return exact
            }
            if let pathMatch = candidates.first(where: {
                $0.appInfo.relativeBundlePath?.caseInsensitiveCompare(bundleId) == .orderedSame
            }) {
                return pathMatch
            }
            let normalizedQuery = bundleId.hasSuffix(".app") ? String(bundleId.dropLast(4)) : bundleId
            if let folderMatch = candidates.first(where: { app in
                guard let rel = app.appInfo.relativeBundlePath else { return false }
                let stripped = rel.hasSuffix(".app") ? String(rel.dropLast(4)) : rel
                return stripped.caseInsensitiveCompare(normalizedQuery) == .orderedSame
            }) {
                return folderMatch
            }
            if let partialBundle = candidates.first(where: {
                $0.bundleIdentifier.localizedCaseInsensitiveContains(bundleId)
            }) {
                return partialBundle
            }
        }
        if !name.isEmpty {
            if let exact = candidates.first(where: { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }) {
                return exact
            }
            if let partial = candidates.first(where: { $0.displayName.localizedCaseInsensitiveContains(name) }) {
                return partial
            }
            if let bundleMatch = candidates.first(where: {
                $0.bundleIdentifier.caseInsensitiveCompare(name) == .orderedSame
                    || $0.bundleIdentifier.localizedCaseInsensitiveContains(name)
            }) {
                return bundleMatch
            }
        }
        return nil
    }

    // MARK: - Installed App Forensic File Inspection Tools

    private struct ResolvedAppInspectionRoot {
        let displayName: String
        let bundleId: String
        let scope: String
        let scopeLabel: String
        let rootURL: URL
        let stopAccess: () -> Void
    }

    private enum AppRootResolution {
        case resolved(ResolvedAppInspectionRoot)
        case failure(LCAgentToolExecutionOutcome)
    }

    private static func isHostInspectionScope(_ scope: String) -> Bool {
        scope == "documents" || scope == "app_group" || scope == "host_bundle"
    }

    private static func isBlockedCredentialFile(at url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        let ext = url.pathExtension.lowercased()
        if ext == "p12" || ext == "pfx" {
            return true
        }
        return name == "pass.txt"
            || name.hasPrefix("certpassword")
            || name.hasPrefix("cert_password")
            || name.hasPrefix("certificatepassword")
    }

    @MainActor
    private static func resolveAppInspectionRoot(args: [String: LCJSONValue]) async -> AppRootResolution {
        let scope = (args["scope"]?.stringValue ?? "bundle")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if isHostInspectionScope(scope) {
            let rootURL: URL
            let scopeLabel: String
            switch scope {
            case "documents":
                rootURL = LCPath.docPath
                scopeLabel = "LiveContainer Documents"
            case "app_group":
                rootURL = LCPath.lcGroupDocPath
                scopeLabel = "LiveContainer App Group"
            case "host_bundle":
                rootURL = Bundle.main.bundleURL
                scopeLabel = "LiveContainer.app bundle"
            default:
                return .failure(LCAgentToolExecutionOutcome(content: "Invalid scope '\(scope)'.", isError: true))
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
                return .failure(LCAgentToolExecutionOutcome(
                    content: "\(scopeLabel) directory does not exist on disk.",
                    isError: true
                ))
            }
            return .resolved(ResolvedAppInspectionRoot(
                displayName: "LiveContainer",
                bundleId: Bundle.main.bundleIdentifier ?? "host",
                scope: scope,
                scopeLabel: scopeLabel,
                rootURL: rootURL,
                stopAccess: {}
            ))
        }

        guard scope == "bundle" || scope == "data" else {
            return .failure(LCAgentToolExecutionOutcome(
                content: "Invalid scope '\(scope)'. Allowed values: 'bundle', 'data', 'documents', 'app_group', or 'host_bundle'.",
                isError: true
            ))
        }

        let bundleId = args["bundle_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !bundleId.isEmpty || !name.isEmpty else {
            return .failure(LCAgentToolExecutionOutcome(
                content: "Provide either 'bundle_id' or 'name' to identify the installed LiveContainer app (or use scope 'documents', 'app_group', or 'host_bundle').",
                isError: true
            ))
        }

        let model = DataManager.shared.model
        guard let app = findInstalledApp(in: model, bundleId: bundleId, name: name) else {
            let sample = model.apps.prefix(10).map { "\($0.displayName) (\($0.bundleIdentifier))" }.joined(separator: ", ")
            return .failure(LCAgentToolExecutionOutcome(
                content: "Could not find installed app matching bundle_id='\(bundleId)' name='\(name)'. Available apps: \(sample)",
                isError: true
            ))
        }

        do {
            try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        } catch {
            return .failure(LCAgentToolExecutionOutcome(
                content: error.localizedDescription,
                isError: true
            ))
        }

        let displayName = app.appInfo.displayName() ?? app.displayName
        let resolvedBundleId = app.bundleIdentifier

        if scope == "bundle" {
            guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
                return .failure(LCAgentToolExecutionOutcome(
                    content: "Installed app '\(displayName)' (\(resolvedBundleId)) has no valid .app bundle path on disk.",
                    isError: true
                ))
            }
            let url = URL(fileURLWithPath: bundlePath, isDirectory: true)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                return .failure(LCAgentToolExecutionOutcome(
                    content: "App bundle directory does not exist on disk for '\(displayName)' (\(resolvedBundleId)).",
                    isError: true
                ))
            }
            return .resolved(ResolvedAppInspectionRoot(
                displayName: displayName,
                bundleId: resolvedBundleId,
                scope: "bundle",
                scopeLabel: ".app bundle",
                rootURL: url,
                stopAccess: {}
            ))
        }

        // scope == "data": resolve the requested or active LiveContainer data container.
        let containerQuery = args["container_folder_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let selectedContainer: LCContainer?
        if !containerQuery.isEmpty {
            let matched = app.uiContainers.first(where: { $0.folderName.caseInsensitiveCompare(containerQuery) == .orderedSame })
                ?? app.uiContainers.first(where: { $0.name.caseInsensitiveCompare(containerQuery) == .orderedSame })
            guard let matched else {
                let available = app.uiContainers.map { "\($0.name)[\($0.folderName)]" }.joined(separator: ", ")
                return .failure(LCAgentToolExecutionOutcome(
                    content: "Data container '\(containerQuery)' not found for '\(displayName)'. Available containers: \(available.isEmpty ? "(none)" : available)",
                    isError: true
                ))
            }
            selectedContainer = matched
        } else {
            selectedContainer = app.uiSelectedContainer ?? app.uiContainers.first
        }

        if let container = selectedContainer {
            let accessed: (url: URL, stopAccess: () -> Void)
            do {
                accessed = try LCAgentLiveContainerTools.resolveAccessibleContainerURL(container)
            } catch {
                return .failure(LCAgentToolExecutionOutcome(
                    content: "Failed to access data container '\(container.name)' [\(container.folderName)] for '\(displayName)': \(error.localizedDescription)",
                    isError: true
                ))
            }
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: accessed.url.path, isDirectory: &isDir)
            guard exists && isDir.boolValue else {
                accessed.stopAccess()
                return .failure(LCAgentToolExecutionOutcome(
                    content: "Data container '\(container.name)' [\(container.folderName)] for '\(displayName)' does not exist on disk yet. Launch the app once first.",
                    isError: true
                ))
            }
            return .resolved(ResolvedAppInspectionRoot(
                displayName: displayName,
                bundleId: resolvedBundleId,
                scope: "data",
                scopeLabel: "data container '\(container.name)' [\(container.folderName)]",
                rootURL: accessed.url,
                stopAccess: accessed.stopAccess
            ))
        }

        if let folderName = (app.uiDefaultDataFolder ?? app.appInfo.dataUUID)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !folderName.isEmpty,
           !folderName.contains("/"),
           !folderName.contains("\\"),
           !folderName.contains("\0"),
           folderName != ".",
           folderName != ".." {
            let primaryBase = app.uiIsShared ? LCPath.lcGroupDataPath : LCPath.dataPath
            let fallbackBase = app.uiIsShared ? LCPath.dataPath : LCPath.lcGroupDataPath
            for base in [primaryBase, fallbackBase] {
                let candidate = base.appendingPathComponent(folderName, isDirectory: true)
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                    return .resolved(ResolvedAppInspectionRoot(
                        displayName: displayName,
                        bundleId: resolvedBundleId,
                        scope: "data",
                        scopeLabel: "data container [\(folderName)]",
                        rootURL: candidate,
                        stopAccess: {}
                    ))
                }
            }
        }

        return .failure(LCAgentToolExecutionOutcome(
            content: "Installed app '\(displayName)' (\(resolvedBundleId)) has no active LiveContainer data container on disk yet.",
            isError: true
        ))
    }

    /// Resolves `relativePath` strictly inside `rootURL`, blocking traversal, absolute paths,
    /// backslashes, NUL bytes, and any symlink component escaping or traversing inside the container.
    private static func resolveSafeAppContainerPath(
        rootURL: URL,
        relativePath: String,
        allowEmpty: Bool
    ) throws -> URL {
        let fm = FileManager.default
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw LCStudioProjectStoreError.fileNotFound(relativePath)
        }

        let canonicalRootURL = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let canonicalRootPath = canonicalRootURL.path
        let rootPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"

        var trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if allowEmpty && (trimmed.isEmpty || trimmed == ".") {
            return canonicalRootURL
        }
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }

        if allowEmpty {
            while trimmed.hasSuffix("/") {
                trimmed.removeLast()
            }
            if trimmed.isEmpty {
                return canonicalRootURL
            }
        }

        let rawComponents = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !rawComponents.isEmpty else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }
        for comp in rawComponents {
            if comp.isEmpty || comp == "." || comp == ".." {
                throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
            }
        }

        var cursorURL = canonicalRootURL
        for comp in rawComponents {
            cursorURL.appendPathComponent(comp)
            if let values = try? cursorURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
               values.isSymbolicLink == true {
                throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
            }
            if fm.fileExists(atPath: cursorURL.path) {
                let resolvedStep = cursorURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolvedStep.hasPrefix(rootPrefix) else {
                    throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
                }
            }
        }

        let finalResolved = cursorURL.resolvingSymlinksInPath().standardizedFileURL
        guard finalResolved.path.hasPrefix(rootPrefix) else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }
        return finalResolved
    }

    @MainActor
    private static func executeAppListFiles(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let resolved: ResolvedAppInspectionRoot
        switch await resolveAppInspectionRoot(args: args) {
        case .resolved(let root):
            resolved = root
        case .failure(let err):
            return err
        }
        defer { resolved.stopAccess() }

        let rootURL = resolved.rootURL
        let displayName = resolved.displayName
        let bundleId = resolved.bundleId
        let scope = resolved.scope
        let scopeLabel = resolved.scopeLabel
        let subPath = args["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let maxResults = min(max(1, args["max_results"]?.intValue ?? 120), 300)

        return await Task.detached(priority: .userInitiated) {
            do {
                let targetDir = try Self.resolveSafeAppContainerPath(
                    rootURL: rootURL,
                    relativePath: subPath,
                    allowEmpty: true
                )
                if scope == "documents" || scope == "app_group" {
                    try await LCAgentBinaryPatchTools.requireUnlockedIfPathInsideInstalledApp(targetDir)
                }
                let fm = FileManager.default
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: targetDir.path, isDirectory: &isDir) else {
                    return LCAgentToolExecutionOutcome(
                        content: "Directory not found in \(scopeLabel): '\(subPath)'.",
                        isError: true
                    )
                }
                guard isDir.boolValue else {
                    return LCAgentToolExecutionOutcome(
                        content: "'\(subPath)' is a file, not a directory. Use app_read_file instead.",
                        isError: true
                    )
                }

                let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
                let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

                // Breadth-first traversal sorted alphabetically per directory so top-level files
                // (Info.plist, executable, Frameworks/, PlugIns/, Documents/, Library/Preferences/)
                // always appear first even in large bundles.
                var queue: [URL] = [targetDir]
                var queueIndex = 0
                var entries: [String] = []
                entries.reserveCapacity(maxResults)
                var hasMore = false

                while queueIndex < queue.count && entries.count < maxResults {
                    let currentDir = queue[queueIndex]
                    queueIndex += 1

                    guard let children = try? fm.contentsOfDirectory(
                        at: currentDir,
                        includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                        options: []
                    ) else {
                        continue
                    }

                    let sortedChildren = children.sorted {
                        $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
                    }

                    for child in sortedChildren {
                        guard let vals = try? child.resourceValues(
                            forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
                        ) else {
                            continue
                        }
                        if vals.isSymbolicLink == true {
                            continue
                        }
                        let canonicalChild = child.resolvingSymlinksInPath().standardizedFileURL.path
                        guard canonicalChild.hasPrefix(rootPrefix) else {
                            continue
                        }
                        let relPath = String(canonicalChild.dropFirst(rootPrefix.count))
                        guard !relPath.isEmpty else { continue }

                        if entries.count >= maxResults {
                            hasMore = true
                            break
                        }

                        if vals.isDirectory == true {
                            entries.append("[DIR] \(relPath)/")
                            queue.append(child)
                        } else {
                            let sizeBytes = Int64(vals.fileSize ?? 0)
                            let sizeText = ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
                            entries.append("\(relPath) (\(sizeText))")
                        }
                    }
                }

                if queueIndex < queue.count {
                    hasMore = true
                }

                let scopeHeader = subPath.isEmpty ? scopeLabel : "\(scopeLabel) under '\(subPath)'"
                if entries.isEmpty {
                    return LCAgentToolExecutionOutcome(
                        content: "No files found in '\(displayName)' (\(bundleId)) \(scopeHeader)."
                    )
                }

                var lines: [String] = [
                    "Files in '\(displayName)' (\(bundleId)) [\(scopeHeader)] (\(entries.count) shown\(hasMore ? ", more available" : "")):"
                ]
                lines.append(contentsOf: entries)
                if hasMore {
                    lines.append("… (capped at \(maxResults) entries; pass a narrower 'path' subdirectory or raise 'max_results' up to 300)")
                }
                return LCAgentToolExecutionOutcome(content: Self.truncateOutput(lines.joined(separator: "\n")))
            } catch {
                return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
            }
        }.value
    }

    @MainActor
    private static func executeAppReadFile(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let relPath = args["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !relPath.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'path'.", isError: true)
        }
        let requestedHexOffset = args["hex_offset"]?.intValue
        let requestedHexLength = args["hex_length"]?.intValue
        if let requestedHexOffset, requestedHexOffset < 0 {
            return LCAgentToolExecutionOutcome(content: "hex_offset must be non-negative.", isError: true)
        }
        let isHexMode = (requestedHexOffset != nil || requestedHexLength != nil)

        let resolved: ResolvedAppInspectionRoot
        switch await resolveAppInspectionRoot(args: args) {
        case .resolved(let root):
            resolved = root
        case .failure(let err):
            return err
        }
        defer { resolved.stopAccess() }

        let rootURL = resolved.rootURL
        let displayName = resolved.displayName
        let bundleId = resolved.bundleId
        let scope = resolved.scope
        let scopeLabel = resolved.scopeLabel
        let startLine = max(1, args["start_line"]?.intValue ?? 1)
        let lineCount = min(max(1, args["line_count"]?.intValue ?? args["max_lines"]?.intValue ?? 150), 300)

        return await Task.detached(priority: .userInitiated) {
            do {
                let fileURL = try Self.resolveSafeAppContainerPath(
                    rootURL: rootURL,
                    relativePath: relPath,
                    allowEmpty: false
                )
                if Self.isHostInspectionScope(scope), Self.isBlockedCredentialFile(at: fileURL) {
                    return LCAgentToolExecutionOutcome(
                        content: "Refusing to read signing credential file '\(relPath)' in scope '\(scope)'.",
                        isError: true
                    )
                }
                if scope == "documents" || scope == "app_group" {
                    try await LCAgentBinaryPatchTools.requireUnlockedIfPathInsideInstalledApp(fileURL)
                }
                let fm = FileManager.default
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: fileURL.path, isDirectory: &isDir) else {
                    return LCAgentToolExecutionOutcome(
                        content: "File not found in \(scopeLabel): '\(relPath)'.",
                        isError: true
                    )
                }
                guard !isDir.boolValue else {
                    return LCAgentToolExecutionOutcome(
                        content: "'\(relPath)' is a directory, not a file. Use app_list_files with path='\(relPath)' instead.",
                        isError: true
                    )
                }

                if isHexMode {
                    let offsetVal = UInt64(max(0, requestedHexOffset ?? 0))
                    let lengthVal = min(max(1, requestedHexLength ?? 512), 4096)
                    let page = try LCFileExplorerService.loadHexPage(
                        at: fileURL,
                        rootURL: rootURL,
                        needsSecurityScope: false,
                        offset: offsetVal,
                        pageSize: lengthVal
                    )
                    let dump = LCFileExplorerService.formatHexDump(data: page.data, baseOffset: page.offset)
                    let endOffset = page.offset + UInt64(page.data.count)
                    let remaining = page.fileSize > endOffset ? page.fileSize - endOffset : 0
                    let nextHint = remaining > 0
                        ? "\n… (\(remaining) byte(s) remaining; pass hex_offset=\(endOffset))"
                        : ""
                    let header = "Hex dump of '\(relPath)' in \(scopeLabel) (offset=\(page.offset) [0x\(String(page.offset, radix: 16))], bytes=\(page.data.count), fileSize=\(page.fileSize)):"
                    let scrubbed = LCAgentKeychain.scrubSecrets(from: dump)
                    return LCAgentToolExecutionOutcome(
                        content: Self.truncateUTF8Bytes("\(header)\n\(scrubbed)\(nextHint)", maxBytes: 24 * 1024, label: "24 KB")
                    )
                }

                let attrs = try fm.attributesOfItem(atPath: fileURL.path)
                let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let sizeText = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)

                // Sniff the first 64 bytes before loading full file contents into memory.
                let headerBytes: Data
                if fileSize > 0 {
                    let handle = try FileHandle(forReadingFrom: fileURL)
                    defer { try? handle.close() }
                    headerBytes = (try? handle.read(upToCount: 64)) ?? Data()
                } else {
                    headerBytes = Data()
                }

                let dumpHint = Self.isHostInspectionScope(scope)
                    ? "Pass hex_offset/hex_length for a hex dump, or run `binary_inspect_macho` / `dump_create_from_app` with `source_path`."
                    : "Run `dump_create_from_app` with bundle_id=\"\(bundleId)\" (set profile=\"full_bundle\" if inspecting an embedded .framework/.dylib) for full static Mach-O extraction, or pass hex_offset/hex_length for a hex dump."

                if let machODesc = Self.describeMachOHeader(headerBytes) {
                    return LCAgentToolExecutionOutcome(
                        content: """
                        Binary file '\(relPath)' in '\(displayName)' (\(bundleId)) [\(scope)]:
                        - format: \(machODesc)
                        - size: \(sizeText) (\(fileSize) bytes)
                        - next step: \(dumpHint)
                        """
                    )
                }

                let maxInspectBytes: Int64 = 4 * 1024 * 1024
                if fileSize > maxInspectBytes {
                    let formatHint = Self.describeCommonBinaryHeader(headerBytes) ?? "large file"
                    return LCAgentToolExecutionOutcome(
                        content: """
                        File '\(relPath)' is \(sizeText) (\(fileSize) bytes, \(formatHint)), exceeding the 4 MB direct read limit.
                        \(dumpHint)
                        """
                    )
                }

                let data = try Data(contentsOf: fileURL)
                let fileExt = fileURL.pathExtension.lowercased()

                var decodedText: String? = nil
                var formatNote = ""

                // 1. Smart Binary Plist & .mobileprovision decoding
                if let plistDecoded = Self.decodePlistToXMLText(data: data, fileExtension: fileExt) {
                    decodedText = plistDecoded.text
                    formatNote = plistDecoded.note
                } else if let utf8 = String(data: data, encoding: .utf8), !utf8.contains("\0") {
                    decodedText = utf8
                } else if (fileExt == "strings" || data.starts(with: Data([0xFF, 0xFE])) || data.starts(with: Data([0xFE, 0xFF]))),
                          let utf16 = String(data: data, encoding: .utf16),
                          !utf16.contains("\0") {
                    decodedText = utf16
                    formatNote = " [UTF-16 text]"
                }

                guard let rawText = decodedText else {
                    let hint = Self.describeCommonBinaryHeader(headerBytes) ?? "binary data"
                    return LCAgentToolExecutionOutcome(
                        content: """
                        Binary file '\(relPath)' in '\(displayName)' (\(bundleId)) [\(scope)]:
                        - format: \(hint)
                        - size: \(sizeText) (\(fileSize) bytes)
                        - hint: Cannot display raw binary bytes as UTF-8 text. \(dumpHint)
                        """
                    )
                }

                let scrubbed = LCAgentKeychain.scrubSecrets(from: rawText)
                let allLines = scrubbed
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map(String.init)
                let totalLines = allLines.count

                if startLine > totalLines {
                    return LCAgentToolExecutionOutcome(
                        content: "File '\(relPath)' has only \(totalLines) line(s); start_line \(startLine) is past EOF."
                    )
                }

                let endLine = min(totalLines, startLine + lineCount - 1)
                var rendered: [String] = [
                    "App '\(displayName)' (\(bundleId)) [\(scope)] \(relPath)\(formatNote) (lines \(startLine)-\(endLine) of \(totalLines), \(sizeText)):"
                ]
                rendered.reserveCapacity(endLine - startLine + 3)
                for lineNo in startLine...endLine {
                    rendered.append(String(format: "%4d | %@", lineNo, allLines[lineNo - 1]))
                }
                if endLine < totalLines {
                    rendered.append("… (\(totalLines - endLine) more line(s) remaining; call app_read_file with start_line=\(endLine + 1))")
                }

                let maxAppReadBytes = 16 * 1024
                return LCAgentToolExecutionOutcome(
                    content: Self.truncateUTF8Bytes(rendered.joined(separator: "\n"), maxBytes: maxAppReadBytes, label: "16 KB")
                )
            } catch {
                return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
            }
        }.value
    }

    private static func decodePlistToXMLText(data: Data, fileExtension: String) -> (text: String, note: String)? {
        let ext = fileExtension.lowercased()
        let isBinaryPlistHeader = data.count >= 6 && data.starts(with: Data("bplist".utf8))

        if ext == "mobileprovision" {
            let startMarkers = [Data("<?xml".utf8), Data("<plist".utf8)]
            let endMarker = Data("</plist>".utf8)
            for marker in startMarkers {
                if let startRange = data.range(of: marker),
                   let endRange = data.range(of: endMarker, in: startRange.lowerBound..<data.endIndex) {
                    let xmlSlice = Data(data[startRange.lowerBound..<endRange.upperBound])
                    var format = PropertyListSerialization.PropertyListFormat.xml
                    if let obj = try? PropertyListSerialization.propertyList(
                        from: xmlSlice,
                        options: [],
                        format: &format
                    ),
                       let prettyData = try? PropertyListSerialization.data(
                        fromPropertyList: obj,
                        format: .xml,
                        options: 0
                       ),
                       let prettyText = String(data: prettyData, encoding: .utf8) {
                        return (prettyText, " [decoded .mobileprovision plist]")
                    }
                    if let rawXML = String(data: xmlSlice, encoding: .utf8) {
                        return (rawXML, " [extracted .mobileprovision XML]")
                    }
                }
            }
            return nil
        }

        guard isBinaryPlistHeader || ext == "plist" || ext == "strings" else {
            return nil
        }

        var format = PropertyListSerialization.PropertyListFormat.xml
        guard let plistObj = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: &format
        ) else {
            return nil
        }

        if format == .binary || isBinaryPlistHeader {
            if let xmlData = try? PropertyListSerialization.data(
                fromPropertyList: plistObj,
                format: .xml,
                options: 0
            ),
               let xmlText = String(data: xmlData, encoding: .utf8) {
                return (xmlText, " [decoded from binary plist]")
            }
        }
        return nil
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, data.count >= offset + 4 else { return nil }
        let base = data.startIndex + offset
        return (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, data.count >= offset + 4 else { return nil }
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    private static func machOCPUName(cpuType: UInt32, cpuSubtype: UInt32) -> String {
        switch cpuType {
        case 0x0100_000C:
            return (cpuSubtype & 0x00FF_FFFF) == 2 ? "arm64e" : "arm64"
        case 0x0200_000C:
            return "arm64_32"
        case 0x0000_000C:
            return "arm (32-bit)"
        case 0x0100_0007:
            return "x86_64"
        case 0x0000_0007:
            return "i386"
        default:
            return String(format: "cpuType=0x%X", cpuType)
        }
    }

    private static func describeMachOHeader(_ header: Data) -> String? {
        guard let magicBE = readUInt32BE(header, at: 0) else { return nil }
        switch magicBE {
        case 0xCFFA_EDFE:
            let cpu = readUInt32LE(header, at: 4) ?? 0
            let sub = readUInt32LE(header, at: 8) ?? 0
            return "Mach-O 64-bit little-endian (\(machOCPUName(cpuType: cpu, cpuSubtype: sub)), magic=0xFEEDFACF)"
        case 0xFEED_FACF:
            let cpu = readUInt32BE(header, at: 4) ?? 0
            let sub = readUInt32BE(header, at: 8) ?? 0
            return "Mach-O 64-bit big-endian (\(machOCPUName(cpuType: cpu, cpuSubtype: sub)), magic=0xFEEDFACF)"
        case 0xCEFA_EDFE:
            let cpu = readUInt32LE(header, at: 4) ?? 0
            let sub = readUInt32LE(header, at: 8) ?? 0
            return "Mach-O 32-bit little-endian (\(machOCPUName(cpuType: cpu, cpuSubtype: sub)), magic=0xFEEDFACE)"
        case 0xFEED_FACE:
            let cpu = readUInt32BE(header, at: 4) ?? 0
            let sub = readUInt32BE(header, at: 8) ?? 0
            return "Mach-O 32-bit big-endian (\(machOCPUName(cpuType: cpu, cpuSubtype: sub)), magic=0xFEEDFACE)"
        case 0xCAFE_BABE:
            if let nfat = readUInt32BE(header, at: 4), (1...20).contains(nfat) {
                return "Universal/Fat Mach-O (\(nfat) slice(s), magic=0xCAFEBABE)"
            }
            return nil
        case 0xBEBA_FECA:
            if let nfat = readUInt32LE(header, at: 4), (1...20).contains(nfat) {
                return "Universal/Fat Mach-O (\(nfat) slice(s), magic=0xBEBAFECA)"
            }
            return nil
        case 0xCAFE_BABF, 0xBFBA_FECA:
            return "Universal/Fat Mach-O 64-bit"
        default:
            return nil
        }
    }

    private static func describeCommonBinaryHeader(_ header: Data) -> String? {
        if header.starts(with: Data([0x89, 0x50, 0x4E, 0x47])) { return "PNG image" }
        if header.starts(with: Data([0xFF, 0xD8, 0xFF])) { return "JPEG image" }
        if header.starts(with: Data("SQLite format 3\0".utf8)) { return "SQLite 3 database" }
        if header.starts(with: Data("PK\u{03}\u{04}".utf8)) { return "ZIP archive" }
        if header.starts(with: Data("%PDF-".utf8)) { return "PDF document" }
        if header.starts(with: Data("BOMStore".utf8)) { return "Apple Compiled Asset Catalog (Assets.car / BOMStore)" }
        if header.starts(with: Data("bplist".utf8)) { return "Binary Property List" }
        return nil
    }

    // MARK: - Live LCDebugAgent Runtime Tool Implementations

    private static let noDebugSessionError = LCAgentToolExecutionOutcome(
        content: "No active Debug Studio session is connected. Call open_app_debug_studio first (or open an app in Debug Studio) before calling debug_* tools.",
        isError: true
    )

    @MainActor
    private static func executeDebugStatus() async -> LCAgentToolExecutionOutcome {
        guard let manager = DataManager.shared.model.activeDebugManager else {
            return noDebugSessionError
        }
        if manager.isConnected {
            await manager.refreshStatusOnly()
        }
        let t = manager.telemetryStore
        let appDesc: String
        if let app = DataManager.shared.model.activeDebugApp {
            appDesc = "\(app.displayName) (\(app.bundleIdentifier))"
        } else if let activeName = LCLiveRuntimeSessionManager.shared.activeAppName, !activeName.isEmpty {
            appDesc = activeName
        } else {
            appDesc = "Unknown"
        }

        let rawStatusLines: [String?] = [
            "Debug Studio Status:",
            "- app: \(appDesc)",
            "- connected: \(manager.isConnected) (connecting: \(manager.isConnecting))",
            manager.connectionError.map { "- connectionError: \($0)" },
            "- pid: \(t.pid)",
            "- localPort: \(t.localPort)",
            "- cpuPercent: \(String(format: "%.1f%%", t.cpuPercent))",
            "- memoryMB: \(String(format: "%.1f MB", t.memoryMB))",
            "- fps: \(t.fps)",
            "- threads: \(t.threadCount)",
            "- isJIT: \(t.isJIT)",
            "- consoleLogs: \(manager.consoleStore.totalCount) (errors: \(manager.consoleStore.errorCount))",
            "- networkRequests: \(manager.networkStore.totalCount) (errors: \(manager.networkStore.errorCount), inFlight: \(manager.networkStore.inFlightCount))",
            "- uiEvents: \(manager.inspectorStore.totalEventCount)"
        ]
        let statusLines = rawStatusLines.compactMap { $0 }

        return LCAgentToolExecutionOutcome(content: statusLines.joined(separator: "\n"))
    }

    private static func executeDebugReadLogs(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let stream = (args["stream"]?.stringValue ?? "all").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let query = (args["query"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = min(max(1, args["limit"]?.intValue ?? 50), 100)

        return await MainActor.run {
            guard let manager = DataManager.shared.model.activeDebugManager else {
                return noDebugSessionError
            }
            let allLogs = manager.consoleStore.logs
            let filtered = allLogs.filter { entry in
                switch stream {
                case "", "all": break
                case "stdio":
                    guard entry.stream == "stdout" || entry.stream == "stderr" else { return false }
                case "nslog":
                    guard entry.stream == "nslog" else { return false }
                case "oslog":
                    guard entry.stream == "oslog" else { return false }
                case "webview", "web":
                    guard entry.stream == "webview" else { return false }
                case "errors", "error":
                    guard entry.isErrorLike else { return false }
                default:
                    guard entry.stream.lowercased() == stream else { return false }
                }
                guard !query.isEmpty else { return true }
                return entry.text.localizedCaseInsensitiveContains(query)
                    || entry.stream.localizedCaseInsensitiveContains(query)
                    || (entry.subsystem?.localizedCaseInsensitiveContains(query) ?? false)
                    || (entry.category?.localizedCaseInsensitiveContains(query) ?? false)
            }

            let recent = Array(filtered.suffix(limit))
            if recent.isEmpty {
                return LCAgentToolExecutionOutcome(
                    content: "No matching console logs (total buffered: \(allLogs.count), errors: \(manager.consoleStore.errorCount))."
                )
            }

            let lines = recent.map { entry -> String in
                let ts = LCDebugFormatting.formatTimestamp(entry.timestamp)
                let tsPrefix = ts.isEmpty ? "" : "[\(ts)] "
                let sub = (entry.subsystem?.isEmpty == false) ? ":\(entry.subsystem!)" : ""
                return "\(tsPrefix)[\(entry.stream.uppercased())/\(entry.effectiveLevel)\(sub)] \(entry.text)"
            }
            let header = "Showing \(recent.count) of \(filtered.count) matching log(s) (total buffered: \(allLogs.count)):"
            return LCAgentToolExecutionOutcome(content: truncateOutput(header + "\n" + lines.joined(separator: "\n")))
        }
    }

    private static func executeDebugReadNetwork(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let hostFilter = (args["host"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let methodFilter = (args["method"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let statusFilter = (args["status"]?.stringValue ?? "all").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let query = (args["query"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = min(max(1, args["limit"]?.intValue ?? 30), 100)

        return await MainActor.run {
            guard let manager = DataManager.shared.model.activeDebugManager else {
                return noDebugSessionError
            }
            let allTx = manager.networkStore.transactions
            let filtered = allTx.filter { tx in
                if !hostFilter.isEmpty && !tx.resolvedHost.localizedCaseInsensitiveContains(hostFilter) {
                    return false
                }
                if !methodFilter.isEmpty && methodFilter != "ALL" && tx.method.uppercased() != methodFilter {
                    return false
                }
                switch statusFilter {
                case "", "all": break
                case "2xx":
                    guard (200...299).contains(tx.statusCode) else { return false }
                case "3xx":
                    guard (300...399).contains(tx.statusCode) else { return false }
                case "4xx":
                    guard (400...499).contains(tx.statusCode) else { return false }
                case "5xx":
                    guard (500...599).contains(tx.statusCode) else { return false }
                case "errors", "error":
                    guard tx.isFailure else { return false }
                case "inflight", "live":
                    guard tx.isInFlight else { return false }
                default:
                    if let exactCode = Int(statusFilter) {
                        guard tx.statusCode == exactCode else { return false }
                    }
                }
                guard !query.isEmpty else { return true }
                return tx.url.localizedCaseInsensitiveContains(query)
                    || tx.mimeType.localizedCaseInsensitiveContains(query)
                    || tx.displaySource.localizedCaseInsensitiveContains(query)
                    || (tx.graphQLOperation?.localizedCaseInsensitiveContains(query) ?? false)
            }

            let slice = Array(filtered.prefix(limit))
            if slice.isEmpty {
                return LCAgentToolExecutionOutcome(
                    content: "No matching network transactions (total captured: \(allTx.count), errors: \(manager.networkStore.errorCount))."
                )
            }

            let lines = slice.map { tx -> String in
                let dur = LCDebugFormatting.formatDuration(tx.durationMs)
                let size = LCDebugFormatting.formatByteCount(tx.effectiveByteCount)
                var row = "- id=\(tx.id) | [\(tx.statusBadgeText)] \(tx.method) \(tx.url) (\(dur), \(size), \(tx.displaySource)\(tx.shortMimeLabel.isEmpty ? "" : "/\(tx.shortMimeLabel)"))"
                if !tx.error.isEmpty {
                    row += " | error=\(tx.error)"
                } else if tx.isFailure && !tx.responseBodyPreview.isEmpty {
                    let preview = String(tx.responseBodyPreview.prefix(160)).replacingOccurrences(of: "\n", with: " ")
                    row += " | body=\(preview)"
                }
                return row
            }
            let header = "Showing \(slice.count) of \(filtered.count) matching transaction(s) (newest first, total captured: \(allTx.count)):"
            return LCAgentToolExecutionOutcome(content: truncateOutput(header + "\n" + lines.joined(separator: "\n")))
        }
    }

    @MainActor
    private static func activeModelCoordinates() -> LCAgentModelCoordinates {
        let config = LCAgentSessionManager.shared.config
        return LCAgentModelCoordinates.preferred(
            provider: config.activeProvider,
            modelId: config.selectedModelID
        )
    }

    private static func resolvedPointSize(for result: LCDebugScreenshotResult) -> (width: Double, height: Double) {
        let scale = (result.scale.isFinite && result.scale > 1.0) ? result.scale : 1.0
        let width: Double
        if let pointWidth = result.pointWidth, pointWidth.isFinite, pointWidth > 0 {
            width = pointWidth
        } else {
            width = max(0, Double(result.width) / scale)
        }
        let height: Double
        if let pointHeight = result.pointHeight, pointHeight.isFinite, pointHeight > 0 {
            height = pointHeight
        } else {
            height = max(0, Double(result.height) / scale)
        }
        return (width, height)
    }

    @MainActor
    private static func executeDebugCaptureScreenshot(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let includeTree = args["include_tree"]?.boolValue ?? true
        let includeImage = args["include_image"]?.boolValue ?? true
        let rawFormat = (args["format"]?.stringValue ?? "jpeg")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let format = (rawFormat == "png") ? "png" : "jpeg"
        let rawMaxWidth = args["max_width"]?.intValue ?? 0
        let maxWidth = rawMaxWidth <= 0 ? 0 : min(max(240, rawMaxWidth), 1080)

        guard let manager = DataManager.shared.model.activeDebugManager else {
            return noDebugSessionError
        }
        let coords = activeModelCoordinates()
        let priorObservation = LCAgentLastObservationCache.get(for: manager)

        do {
            let result = try await manager.captureScreenshot(
                includeTree: includeTree,
                maxWidth: maxWidth,
                includeImage: includeImage,
                format: format,
                quality: 0.78
            )
            let rawSize = resolvedPointSize(for: result)
            let pointWidth = rawSize.width > 0 ? rawSize.width : (priorObservation?.pointWidth ?? 0)
            let pointHeight = rawSize.height > 0 ? rawSize.height : (priorObservation?.pointHeight ?? 0)
            let keyboardVisible = result.keyboardVisible == true

            if includeTree, let elements = result.elements {
                let observation = LCAgentScreenObservation(
                    elements: elements,
                    pointWidth: pointWidth,
                    pointHeight: pointHeight,
                    keyboardVisible: keyboardVisible
                )
                LCAgentLastObservationCache.record(observation, for: manager)
            }

            let resolvedMime: String
            if let mime = result.mimeType, !mime.isEmpty {
                resolvedMime = mime
            } else {
                resolvedMime = (format == "png") ? "image/png" : "image/jpeg"
            }

            var meta: [String] = ["ok=\(result.ok)"]
            if includeImage {
                meta.append("mime=\(resolvedMime)")
            }
            if pointWidth > 0, pointHeight > 0 {
                meta.append(String(format: "points=%.0fx%.0f", pointWidth, pointHeight))
            }
            if coords == .normalized1000, pointWidth > 0, pointHeight > 0 {
                meta.append("coords=0-1000")
            }
            if keyboardVisible {
                meta.append("keyboard=up")
            }

            let header: String
            if includeImage {
                header = "Captured screenshot: \(result.width)x\(result.height) @\(String(format: "%.1f", result.scale))x (\(meta.joined(separator: ", ")))."
            } else {
                header = "Captured UI tree (image omitted, \(meta.joined(separator: ", ")))."
            }
            var lines: [String] = [header]

            if let elements = result.elements, !elements.isEmpty {
                let elementLimit = 150
                lines.append("Accessibility elements (\(elements.count)):")
                lines.append(contentsOf: LCAgentElementFormatter.formatElements(
                    elements,
                    pointWidth: pointWidth,
                    pointHeight: pointHeight,
                    coordinates: coords,
                    limit: elementLimit
                ))
                if elements.count > elementLimit {
                    lines.append("… (\(elements.count - elementLimit) more elements omitted)")
                }
            }
            let base64 = (includeImage && !result.pngBase64.isEmpty) ? result.pngBase64 : nil
            let content = truncateOutput(LCAgentKeychain.scrubSecrets(from: lines.joined(separator: "\n")))
            return LCAgentToolExecutionOutcome(
                content: content,
                imageBase64: base64
            )
        } catch {
            return LCAgentToolExecutionOutcome(
                content: "Failed to capture screenshot: \(error.localizedDescription)",
                isError: true
            )
        }
    }

    @MainActor
    private static func executeDebugDriveUI(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let rawSteps = args["steps"]?.arrayValue, !rawSteps.isEmpty else {
            return LCAgentToolExecutionOutcome(
                content: "Missing or empty required parameter 'steps'.",
                isError: true
            )
        }
        if rawSteps.count > 25 {
            return LCAgentToolExecutionOutcome(
                content: "Too many UI steps (\(rawSteps.count)); maximum is 25 steps per call.",
                isError: true
            )
        }

        let confirmRisky = args["confirm_risky"]?.boolValue ?? false
        let settle = args["settle"]?.boolValue ?? true
        let strictTrust = args["strict_trust"]?.boolValue ?? true

        guard let manager = DataManager.shared.model.activeDebugManager else {
            return noDebugSessionError
        }
        let coords = activeModelCoordinates()
        let cachedObservation = LCAgentLastObservationCache.get(for: manager)
        let knownPointWidth = cachedObservation?.pointWidth ?? 0
        let knownPointHeight = cachedObservation?.pointHeight ?? 0

        let allowedActions: Set<String> = ["tap", "tap_xy", "scroll", "type", "enter", "back", "wait"]
        var parsedSteps: [LCDebugDriveStep] = []
        parsedSteps.reserveCapacity(rawSteps.count)

        for (idx, stepValue) in rawSteps.enumerated() {
            guard let obj = stepValue.objectValue,
                  let action = obj["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  allowedActions.contains(action) else {
                return LCAgentToolExecutionOutcome(
                    content: "Step \(idx) has an invalid or missing 'action' (allowed: tap, tap_xy, scroll, type, enter, back, wait).",
                    isError: true
                )
            }
            let ms = obj["ms"]?.intValue.map { min(max(0, $0), 10_000) }
            let clear = obj["clear"]?.boolValue
            var screenX: Double? = nil
            var screenY: Double? = nil

            if action == "tap_xy" {
                guard let rawX = obj["x"]?.doubleValue,
                      let rawY = obj["y"]?.doubleValue,
                      rawX.isFinite,
                      rawY.isFinite else {
                    return LCAgentToolExecutionOutcome(
                        content: "Step \(idx) ('tap_xy') requires finite numeric 'x' and 'y' coordinates.",
                        isError: true
                    )
                }
                if knownPointWidth > 0, knownPointHeight > 0 {
                    let converted = coords.toScreen(x: rawX, y: rawY, width: knownPointWidth, height: knownPointHeight)
                    screenX = converted.0
                    screenY = converted.1
                } else {
                    screenX = rawX
                    screenY = rawY
                }
            } else if let rawX = obj["x"]?.doubleValue,
                      let rawY = obj["y"]?.doubleValue,
                      rawX.isFinite,
                      rawY.isFinite {
                if knownPointWidth > 0, knownPointHeight > 0 {
                    let converted = coords.toScreen(x: rawX, y: rawY, width: knownPointWidth, height: knownPointHeight)
                    screenX = converted.0
                    screenY = converted.1
                } else {
                    screenX = rawX
                    screenY = rawY
                }
            }

            parsedSteps.append(LCDebugDriveStep(
                action: action,
                index: obj["index"]?.intValue,
                label: obj["label"]?.stringValue,
                text: obj["text"]?.stringValue,
                direction: obj["direction"]?.stringValue,
                ms: ms,
                clear: clear,
                x: screenX,
                y: screenY
            ))
        }

        var trustedSteps: [LCDebugDriveStep] = []
        var trustDroppedCount = 0
        if strictTrust, let cachedObservation {
            var trust: LCAgentScreenTrust = .asObserved
            for (idx, step) in parsedSteps.enumerated() {
                if idx == 0 || trust.permits(step) {
                    trustedSteps.append(step)
                    trust = trust.after(step, in: cachedObservation)
                } else {
                    trustDroppedCount = parsedSteps.count - idx
                    break
                }
            }
        } else {
            trustedSteps = parsedSteps
        }

        var blockedRiskIndex: Int? = nil
        var blockedRiskReason: String? = nil
        if !confirmRisky {
            for (idx, step) in trustedSteps.enumerated() {
                if let reason = LCAgentUIRiskGate.riskReason(for: step, in: cachedObservation) {
                    blockedRiskIndex = idx
                    blockedRiskReason = reason
                    break
                }
            }
        }

        if let riskIdx = blockedRiskIndex, let riskReason = blockedRiskReason, riskIdx == 0 {
            let step = trustedSteps[0]
            let message = "Blocked by RiskGate at step #0 (\(step.action)): \(riskReason). "
                + "No steps were executed (\(parsedSteps.count) step(s) skipped). "
                + "Confirm this action with the user via ask_user, then re-call debug_drive_ui with confirm_risky: true."
            return LCAgentToolExecutionOutcome(
                content: LCAgentKeychain.scrubSecrets(from: message),
                isError: true
            )
        }

        let stepsToRun: [LCDebugDriveStep]
        if let riskIdx = blockedRiskIndex {
            stepsToRun = Array(trustedSteps.prefix(riskIdx))
        } else {
            stepsToRun = trustedSteps
        }

        do {
            let result = try await manager.driveUI(steps: stepsToRun)
            let didRunNonWait = result.results.contains { $0.ok && $0.action.lowercased() != "wait" }

            var settledResult: LCDebugScreenshotResult? = nil
            if settle && didRunNonWait {
                settledResult = await LCAgentScreenSettling.waitUntilSettled(manager: manager)
            }

            let finalElements = settledResult?.elements ?? result.elements
            let finalKeyboardVisible = settledResult?.keyboardVisible ?? result.keyboardVisible ?? false
            let settledSize = settledResult.map { resolvedPointSize(for: $0) }
            let finalPointWidth: Double
            if let settledSize, settledSize.width > 0 {
                finalPointWidth = settledSize.width
            } else {
                finalPointWidth = knownPointWidth
            }
            let finalPointHeight: Double
            if let settledSize, settledSize.height > 0 {
                finalPointHeight = settledSize.height
            } else {
                finalPointHeight = knownPointHeight
            }

            if let finalElements {
                let updatedObservation = LCAgentScreenObservation(
                    elements: finalElements,
                    pointWidth: finalPointWidth,
                    pointHeight: finalPointHeight,
                    keyboardVisible: finalKeyboardVisible
                )
                LCAgentLastObservationCache.record(updatedObservation, for: manager)
            }

            var headerMeta: [String] = [
                "ok=\(result.ok)",
                "executed=\(result.results.count)/\(parsedSteps.count)"
            ]
            if settledResult?.elements != nil {
                headerMeta.append("settled=true")
            }
            if finalKeyboardVisible {
                headerMeta.append("keyboard=up")
            }
            if coords == .normalized1000, finalPointWidth > 0, finalPointHeight > 0 {
                headerMeta.append("coords=0-1000")
            }

            var lines: [String] = ["UI driver completed (\(headerMeta.joined(separator: ", "))):"]
            for stepResult in result.results {
                let status = stepResult.ok ? "OK" : "FAIL"
                let detail = (stepResult.detail?.isEmpty == false) ? " — \(stepResult.detail!)" : ""
                lines.append("  #\(stepResult.index) [\(status)] \(stepResult.action)\(detail)")
            }

            if let riskIdx = blockedRiskIndex, let riskReason = blockedRiskReason {
                let step = trustedSteps[riskIdx]
                let skippedCount = parsedSteps.count - riskIdx
                lines.append(
                    "Blocked by RiskGate at step #\(riskIdx) (\(step.action)): \(riskReason). "
                    + "Stopped before executing \(skippedCount) remaining step(s). "
                    + "Do not repeat already-succeeded steps above; confirm with the user via ask_user, then re-call debug_drive_ui with the remaining step(s) and confirm_risky: true."
                )
                if trustDroppedCount > 0 {
                    lines.append("Note: ScreenTrust also deferred \(trustDroppedCount) step(s) starting at #\(trustedSteps.count).")
                }
            } else if trustDroppedCount > 0 {
                lines.append(
                    "Stopped by ScreenTrust after \(trustedSteps.count) step(s); skipped \(trustDroppedCount) remaining step(s) starting at #\(trustedSteps.count) "
                    + "because the preceding action may have changed screen layout. Inspect the updated elements below and continue (or pass strict_trust: false)."
                )
            }

            if let elements = finalElements, !elements.isEmpty {
                let elementLimit = 120
                lines.append("Updated accessibility elements (\(elements.count)):")
                let formatted = LCAgentElementFormatter.formatElements(
                    elements,
                    pointWidth: finalPointWidth,
                    pointHeight: finalPointHeight,
                    coordinates: coords,
                    limit: elementLimit
                )
                for line in formatted {
                    lines.append("  \(line)")
                }
                if elements.count > elementLimit {
                    lines.append("  … (\(elements.count - elementLimit) more elements omitted)")
                }
            }

            let content = truncateOutput(LCAgentKeychain.scrubSecrets(from: lines.joined(separator: "\n")))
            return LCAgentToolExecutionOutcome(
                content: content,
                isError: !result.ok || blockedRiskReason != nil
            )
        } catch {
            return LCAgentToolExecutionOutcome(
                content: "Failed to drive UI: \(error.localizedDescription)",
                isError: true
            )
        }
    }

    @MainActor
    private static func executeDebugViewHierarchy(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let maxDepth = min(max(1, args["max_depth"]?.intValue ?? 8), 20)
        let includeHidden = args["include_hidden"]?.boolValue ?? false

        guard let manager = DataManager.shared.model.activeDebugManager else {
            return noDebugSessionError
        }
        guard manager.isConnected else {
            return LCAgentToolExecutionOutcome(
                content: "Debug Studio is not yet connected to the guest Debug Agent.",
                isError: true
            )
        }
        await manager.loadHierarchy()

        let windows = manager.inspectorStore.hierarchyWindows
        if windows.isEmpty {
            let rawText = manager.inspectorStore.hierarchyText
            if rawText.isEmpty {
                return LCAgentToolExecutionOutcome(content: "View hierarchy is empty.", isError: true)
            }
            return LCAgentToolExecutionOutcome(content: truncateOutput(rawText, limit: 16_000))
        }

        var lines: [String] = ["View Hierarchy (\(windows.count) window(s)):"]
        var nodeBudget = 300

        func renderNode(_ node: LCDebugHierarchyNode, depth: Int) {
            guard nodeBudget > 0 else { return }
            if !includeHidden && node.isHidden { return }
            let indent = String(repeating: "  ", count: depth)
            var desc = "\(indent)- \(node.className)"
            if !node.frame.isEmpty { desc += " \(node.frame)" }
            if let vc = node.viewController, !vc.isEmpty { desc += " [VC: \(vc)]" }
            if let aid = node.accessibilityId, !aid.isEmpty { desc += " (id=\(aid))" }
            if node.isHidden { desc += " [hidden]" }
            else if node.alpha < 0.99 { desc += String(format: " [alpha=%.2f]", node.alpha) }
            lines.append(desc)
            nodeBudget -= 1

            if depth < maxDepth {
                for child in node.children {
                    renderNode(child, depth: depth + 1)
                    if nodeBudget <= 0 { break }
                }
            } else if !node.children.isEmpty {
                lines.append("\(indent)  … (\(node.children.count) child view(s) deeper than max_depth=\(maxDepth))")
            }
        }

        for window in windows {
            let keyTag = window.isKeyWindow ? " [KEY]" : ""
            lines.append("Window: \(window.windowClass)\(keyTag) frame=\(window.frame) rootVC=\(window.rootViewController)")
            if let rootNode = window.rootNode {
                renderNode(rootNode, depth: 1)
            }
        }

        if nodeBudget <= 0 {
            lines.append("… (truncated after 300 view nodes)")
        }
        return LCAgentToolExecutionOutcome(content: truncateOutput(lines.joined(separator: "\n"), limit: 16_000))
    }

    @MainActor
    private static func executeDebugReadTests() async -> LCAgentToolExecutionOutcome {
        guard let manager = DataManager.shared.model.activeDebugManager else {
            return noDebugSessionError
        }
        do {
            let result = try await manager.fetchTestEvents()
            if !result.available {
                return LCAgentToolExecutionOutcome(
                    content: "Test event stream is not available in this guest session (ok=\(result.ok), available=false)."
                )
            }
            if result.events.isEmpty {
                return LCAgentToolExecutionOutcome(
                    content: "Test events available (ok=\(result.ok)), 0 events recorded so far."
                )
            }
            var lines: [String] = ["Test events (\(result.events.count)):"]
            for (idx, event) in result.events.prefix(100).enumerated() {
                let pairs = event.keys.sorted().map { "\($0)=\(event[$0] ?? "")" }.joined(separator: ", ")
                lines.append("[\(idx)] \(pairs)")
            }
            if result.events.count > 100 {
                lines.append("… (\(result.events.count - 100) more events omitted)")
            }
            return LCAgentToolExecutionOutcome(content: truncateOutput(lines.joined(separator: "\n")))
        } catch {
            return LCAgentToolExecutionOutcome(
                content: "Failed to read test events: \(error.localizedDescription)",
                isError: true
            )
        }
    }

    // MARK: - Organized Binary Dump Manager Tool Implementations

    @MainActor
    private static func executeDumpCreateFromApp(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> LCAgentToolExecutionOutcome {
        let bundleId = args["bundle_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sourcePath = args["source_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawProfile = args["profile"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let includeEmbedded = args["include_embedded_frameworks"]?.boolValue ?? false
        let preserveNotesQuery = args["preserve_notes_from"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let profile: LCDumpProfile
        if !rawProfile.isEmpty {
            guard let parsed = LCDumpProfile(rawValue: rawProfile) else {
                return LCAgentToolExecutionOutcome(
                    content: "Invalid profile '\(rawProfile)'. Allowed values: 'quick_triage', 'standard', or 'full_bundle'.",
                    isError: true
                )
            }
            profile = parsed
        } else {
            profile = includeEmbedded ? .fullBundle : .standard
        }

        let store = LCDumpStore.shared
        var preserveNotesDumpId: String? = nil
        if !preserveNotesQuery.isEmpty {
            if store.entries.isEmpty {
                await store.reloadIndex()
            }
            if let exactId = store.entries.first(where: { $0.dumpId.caseInsensitiveCompare(preserveNotesQuery) == .orderedSame }) {
                preserveNotesDumpId = exactId.dumpId
            } else if let byName = store.entries
                .filter({
                    $0.displayName.caseInsensitiveCompare(preserveNotesQuery) == .orderedSame
                        || $0.bundleIdentifier.caseInsensitiveCompare(preserveNotesQuery) == .orderedSame
                })
                .sorted(by: { $0.createdAt > $1.createdAt })
                .first {
                preserveNotesDumpId = byName.dumpId
            } else {
                guard !preserveNotesQuery.contains("/"),
                      !preserveNotesQuery.contains("\\"),
                      !preserveNotesQuery.contains("\0"),
                      preserveNotesQuery != ".",
                      preserveNotesQuery != "..",
                      !preserveNotesQuery.contains("..") else {
                    return LCAgentToolExecutionOutcome(
                        content: "Invalid preserve_notes_from identifier: '\(preserveNotesQuery)'.",
                        isError: true
                    )
                }
                let candidateDir = store.dumpDirectoryURL(for: preserveNotesQuery)
                guard FileManager.default.fileExists(atPath: candidateDir.path) else {
                    return LCAgentToolExecutionOutcome(
                        content: "Dump '\(preserveNotesQuery)' specified in preserve_notes_from was not found. Call dumps_list to view available dump IDs.",
                        isError: true
                    )
                }
                preserveNotesDumpId = preserveNotesQuery
            }
        }

        var tempCleanupURL: URL? = nil
        defer {
            if let tempCleanupURL {
                LCPackageStagingManager.unregisterActiveSession(tempCleanupURL.lastPathComponent)
                try? FileManager.default.removeItem(at: tempCleanupURL)
            }
        }

        let sourceURL: URL
        let dumpDisplayName: String
        let progressLabel: String
        let resolvedBundleId: String?

        if !sourcePath.isEmpty {
            let resolvedURL: URL
            do {
                resolvedURL = try LCAgentBinaryPatchTools.resolveAllowedLocalPath(sourcePath, preferModules: false)
                try await LCAgentBinaryPatchTools.requireUnlockedIfPathInsideInstalledApp(resolvedURL)
            } catch {
                return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir) else {
                return LCAgentToolExecutionOutcome(content: "Source path not found: '\(sourcePath)'.", isError: true)
            }
            let ext = resolvedURL.pathExtension.lowercased()
            if !isDir.boolValue && (ext == "ipa" || ext == "tipa") {
                progressHandler?("Extracting \(resolvedURL.lastPathComponent)…", "Unpacking archive for dump…")
                do {
                    let extracted: (tempDir: URL, appURL: URL) = try await Task.detached(priority: .userInitiated) {
                        let fm = FileManager.default
                        let tempDir = try LCPackageStagingManager.makeSessionDirectory(fileManager: fm)
                        do {
                            if let extractError = LCExtractArchiveAtPath(resolvedURL.path, tempDir.path, .normalizePermissions, nil) {
                                throw LCBinaryPatchError.ioFailed("Failed to extract archive '\(resolvedURL.lastPathComponent)': \(extractError)")
                            }
                            let appURL = try LCAgentBinaryPatchTools.locateAppBundleInExtractedIPA(rootDir: tempDir, fileManager: fm)
                            return (tempDir, appURL)
                        } catch {
                            LCPackageStagingManager.unregisterActiveSession(tempDir.lastPathComponent)
                            try? fm.removeItem(at: tempDir)
                            throw error
                        }
                    }.value
                    tempCleanupURL = extracted.tempDir
                    sourceURL = extracted.appURL
                    dumpDisplayName = ""
                    progressLabel = extracted.appURL.deletingPathExtension().lastPathComponent
                    resolvedBundleId = nil
                } catch {
                    return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
                }
            } else {
                sourceURL = resolvedURL
                dumpDisplayName = isDir.boolValue ? "" : resolvedURL.lastPathComponent
                progressLabel = resolvedURL.deletingPathExtension().lastPathComponent.isEmpty
                    ? resolvedURL.lastPathComponent
                    : resolvedURL.deletingPathExtension().lastPathComponent
                resolvedBundleId = nil
            }
        } else {
            guard !bundleId.isEmpty || !name.isEmpty else {
                return LCAgentToolExecutionOutcome(
                    content: "Provide 'bundle_id', 'name', or 'source_path' to create an Organized Binary Dump.",
                    isError: true
                )
            }

            let model = DataManager.shared.model
            guard let app = findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                let sample = model.apps.prefix(10).map { "\($0.displayName) (\($0.bundleIdentifier))" }.joined(separator: ", ")
                return LCAgentToolExecutionOutcome(
                    content: "Could not find installed app matching bundle_id='\(bundleId)' name='\(name)'. Available apps: \(sample)",
                    isError: true
                )
            }

            do {
                try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
            } catch {
                return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
            }

            guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
                return LCAgentToolExecutionOutcome(
                    content: "Installed app '\(app.displayName)' (\(app.bundleIdentifier)) has no valid .app bundle path on disk.",
                    isError: true
                )
            }

            let appURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
            guard FileManager.default.fileExists(atPath: appURL.path) else {
                return LCAgentToolExecutionOutcome(
                    content: "App bundle directory does not exist on disk at '\(bundlePath)'.",
                    isError: true
                )
            }

            sourceURL = appURL
            let displayName = app.appInfo.displayName() ?? app.displayName
            dumpDisplayName = displayName
            progressLabel = displayName
            let rawBundleId = app.appInfo.bundleIdentifier()?.trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedBundleId = (rawBundleId?.isEmpty == false) ? rawBundleId : nil
        }

        do {
            let progressTask: Task<Void, Never>?
            if let progressHandler {
                progressHandler("Dumping \(progressLabel)…", "0% · Starting static dump…")
                progressTask = Task { @MainActor in
                    var lastDetail = ""
                    while !Task.isCancelled {
                        if let prog = store.activeProgress {
                            let pct = Int((min(max(prog.fraction, 0), 1) * 100).rounded())
                            let targetPart = prog.totalTargets > 1
                                ? " (\(prog.completedTargets)/\(prog.totalTargets): \(prog.currentTargetName))"
                                : ""
                            let detail = "\(pct)% · \(prog.phase)\(targetPart)"
                            if detail != lastDetail {
                                lastDetail = detail
                                progressHandler("Dumping \(progressLabel)…", detail)
                            }
                        }
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                }
            } else {
                progressTask = nil
            }
            defer {
                progressTask?.cancel()
            }

            let manifest = try await store.createDump(
                sourceURL: sourceURL,
                displayName: dumpDisplayName,
                bundleIdentifier: resolvedBundleId,
                profile: profile,
                rootURL: nil,
                needsSecurityScope: false,
                preservingNotesFrom: preserveNotesDumpId
            )
            progressHandler?("Dumping \(progressLabel)…", "100% · Dump complete")

            let dumpDir = store.dumpDirectoryURL(for: manifest.dumpId)
            let sizeText = ByteCountFormatter.string(fromByteCount: manifest.storage.totalBytes, countStyle: .file)
            let totalFunctionStarts = manifest.targets.reduce(0) { $0 + $1.counts.functionStarts }
            let totalSwiftConformances = manifest.targets.reduce(0) { $0 + $1.counts.swiftConformances }
            let totalExports = manifest.targets.reduce(0) { $0 + $1.counts.exports }
            let totalSymtab = manifest.targets.reduce(0) { $0 + $1.counts.symtab }
            let hasObjCHeaders = manifest.targets.contains(where: \.hasObjCHeaders)

            // Inspect entitlements status from manifest highlights and extracted artifacts on disk.
            let fm = FileManager.default
            var entitlementFiles: [String] = []
            for target in manifest.targets {
                let xmlRel = "targets/\(target.slug)/macho/entitlements.plist"
                let derRel = "targets/\(target.slug)/macho/der_entitlements.xml"
                if fm.fileExists(atPath: dumpDir.appendingPathComponent(xmlRel).path) {
                    entitlementFiles.append(xmlRel)
                } else if fm.fileExists(atPath: dumpDir.appendingPathComponent(derRel).path) {
                    entitlementFiles.append(derRel)
                }
            }

            let entitlementsStatus: String
            if !manifest.highlightEntitlements.isEmpty {
                let preview = manifest.highlightEntitlements.prefix(12).joined(separator: ", ")
                let suffix = manifest.highlightEntitlements.count > 12 ? " (+\(manifest.highlightEntitlements.count - 12) more)" : ""
                let fileHint = entitlementFiles.first.map { " | file=\($0)" } ?? ""
                entitlementsStatus = "present (\(manifest.highlightEntitlements.count) highlighted: \(preview)\(suffix))\(fileHint)"
            } else if let firstEnt = entitlementFiles.first {
                entitlementsStatus = "extracted (\(entitlementFiles.count) target file(s), e.g. \(firstEnt))"
            } else {
                entitlementsStatus = "none extracted (unsigned / ad-hoc or empty entitlements blob)"
            }

            let mainSlug = manifest.targets.first?.slug ?? "main"
            var lines: [String] = [
                "dump_id: \(manifest.dumpId)",
                "Created Organized Static Binary Dump:",
                "- folder: Dumps/\(dumpDir.lastPathComponent)/ (\(manifest.storage.fileCount) file(s), \(sizeText))",
                "- app: \(manifest.displayName) (\(manifest.bundleIdentifier) v\(manifest.version) build \(manifest.build))",
                "- profile: \(manifest.profile.displayName) (\(manifest.profile.rawValue))",
                "- targets: \(manifest.targetCount) (encrypted=\(manifest.encryptedTargets), compat_issues=\(manifest.compatibilityIssues), warnings=\(manifest.compatibilityWarnings))",
                "- objc: \(manifest.totalObjCClasses) classes, \(manifest.totalObjCProtocols) protocols, \(manifest.totalObjCCategories) categories\(hasObjCHeaders ? " (full method headers with // IMP generated)" : "")",
                "- swift: \(manifest.totalSwiftTypes) nominal types, \(totalSwiftConformances) conformances",
                "- functions: \(totalFunctionStarts) LC_FUNCTION_STARTS entries",
                "- symbols: \(manifest.totalSymbols) total (exports=\(totalExports), symtab=\(totalSymtab))",
                "- entitlements: \(entitlementsStatus)",
                "- strings: \(manifest.totalStrings) extracted & indexed"
            ]

            if let preserveNotesDumpId {
                lines.append("- preserved notes from: \(preserveNotesDumpId) (notes: \(manifest.notes.isEmpty ? "none" : manifest.notes.joined(separator: ", ")))")
            }

            if !manifest.targets.isEmpty {
                lines.append("- target breakdown:")
                for target in manifest.targets.prefix(30) {
                    let encTag = target.isEncrypted ? ", ENCRYPTED" : ""
                    lines.append(
                        "  - slug=\(target.slug) | \(target.displayName) (\(target.kind), \(target.architecture)\(encTag)) | objc=\(target.counts.objcClasses), swift=\(target.counts.swiftTypes), funcs=\(target.counts.functionStarts), strings=\(target.counts.strings)"
                    )
                }
                if manifest.targets.count > 30 {
                    lines.append("  … (\(manifest.targets.count - 30) more target(s) omitted; call dump_summary for full list)")
                }
            }

            lines.append("""

            Recommended next steps:
            1. `dump_summary(dump_id: "\(manifest.dumpId)")` — read SUMMARY.md overview and full target list.
            2. `dump_search(dump_id: "\(manifest.dumpId)", query: "<term>", scope: "all|objc|swift|symbols|strings|entitlements|dylibs")` — fast SQLite FTS5 search across classes, methods, Swift types, URLs, and symbols.
            3. `dump_read_file(dump_id: "\(manifest.dumpId)", relative_path: "targets/\(mainSlug)/objc/Umbrella.h")` (or paths returned by `dump_search`) — inspect generated ObjC/Swift headers, entitlements, and strings.
            4. `dump_write_note(dump_id: "\(manifest.dumpId)", content: "...")` — save reverse-engineering findings into persistent `notes/findings.md`.
            """)

            return LCAgentToolExecutionOutcome(content: truncateOutput(lines.joined(separator: "\n"), limit: 24_000))
        } catch {
            return LCAgentToolExecutionOutcome(
                content: "Failed to create static dump for '\(progressLabel)': \(error.localizedDescription)",
                isError: true
            )
        }
    }

    @MainActor
    private static func executeDumpDelete(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return LCAgentToolExecutionOutcome(
                content: "Deleting a binary dump is destructive and requires explicit confirm=true.",
                isError: true
            )
        }
        guard let dumpId = args["dump_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !dumpId.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'dump_id'.", isError: true)
        }
        guard !dumpId.contains("/"),
              !dumpId.contains("\\"),
              !dumpId.contains("\0"),
              dumpId != ".",
              dumpId != "..",
              !dumpId.contains("..") else {
            return LCAgentToolExecutionOutcome(content: "Invalid dump identifier: '\(dumpId)'.", isError: true)
        }

        let store = LCDumpStore.shared
        if store.entries.isEmpty {
            await store.reloadIndex()
        }
        let existingEntry = store.entries.first(where: { $0.dumpId == dumpId })
        let dumpDir = store.dumpDirectoryURL(for: dumpId)
        guard existingEntry != nil || FileManager.default.fileExists(atPath: dumpDir.path) else {
            return LCAgentToolExecutionOutcome(
                content: "Binary dump '\(dumpId)' was not found. Call dumps_list to view available dump IDs.",
                isError: true
            )
        }

        do {
            try await store.deleteDump(dumpId: dumpId)
            if let entry = existingEntry {
                return LCAgentToolExecutionOutcome(
                    content: "Deleted binary dump '\(dumpId)' (\(entry.displayName), \(entry.bundleIdentifier) v\(entry.version))."
                )
            }
            return LCAgentToolExecutionOutcome(
                content: "Deleted binary dump '\(dumpId)'."
            )
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    @MainActor
    private static func executeDumpsList(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let query = (args["query"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let store = LCDumpStore.shared
        if store.entries.isEmpty {
            await store.reloadIndex()
        }
        let entries = store.entries

        let filtered = entries.filter { entry in
            guard !query.isEmpty else { return true }
            return entry.dumpId.localizedCaseInsensitiveContains(query)
                || entry.displayName.localizedCaseInsensitiveContains(query)
                || entry.bundleIdentifier.localizedCaseInsensitiveContains(query)
                || entry.version.localizedCaseInsensitiveContains(query)
        }

        if filtered.isEmpty {
            return LCAgentToolExecutionOutcome(
                content: query.isEmpty
                    ? "No binary dumps found in LiveContainer's Dump Manager."
                    : "No binary dumps matched '\(query)'."
            )
        }

        let lines = filtered.map { e in
            let sizeText = ByteCountFormatter.string(fromByteCount: e.totalBytes, countStyle: .file)
            return "- \(e.dumpId) | \(e.displayName) (\(e.bundleIdentifier) v\(e.version)) | arch=\(e.architecture) | profile=\(e.profile.rawValue) | targets=\(e.targetCount) | objc=\(e.totalObjCClasses) | swift=\(e.totalSwiftTypes) | symbols=\(e.totalSymbols) | encrypted=\(e.encryptedTargets) | issues=\(e.compatibilityIssues) | size=\(sizeText)"
        }
        return LCAgentToolExecutionOutcome(
            content: truncateOutput("Binary dumps (\(filtered.count)):\n" + lines.joined(separator: "\n"))
        )
    }

    @MainActor
    private static func executeDumpSummary(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let dumpId = args["dump_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !dumpId.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'dump_id'.", isError: true)
        }

        do {
            let store = LCDumpStore.shared
            let manifest = try await store.loadManifest(dumpId: dumpId)
            let summaryMD = (try? await store.loadSummaryMarkdown(dumpId: dumpId)) ?? ""

            var lines: [String] = [
                "Manifest for \(manifest.dumpId):",
                "- app: \(manifest.displayName) (\(manifest.bundleIdentifier) v\(manifest.version) build \(manifest.build))",
                "- profile: \(manifest.profile.displayName)",
                "- totals: ObjC classes=\(manifest.totalObjCClasses), protocols=\(manifest.totalObjCProtocols), categories=\(manifest.totalObjCCategories), Swift types=\(manifest.totalSwiftTypes), symbols=\(manifest.totalSymbols), strings=\(manifest.totalStrings)",
                "- targets (\(manifest.targets.count), encrypted=\(manifest.encryptedTargets)):"
            ]
            for target in manifest.targets.prefix(40) {
                lines.append("  - slug=\(target.slug) | \(target.displayName) (\(target.kind), \(target.architecture)\(target.isEncrypted ? ", ENCRYPTED" : "")) | objc=\(target.counts.objcClasses), swift=\(target.counts.swiftTypes), strings=\(target.counts.strings)")
            }
            if !manifest.notes.isEmpty {
                lines.append("- notes: \(manifest.notes.joined(separator: ", "))")
            }
            if !summaryMD.isEmpty {
                lines.append("\n--- SUMMARY.md ---\n\(summaryMD)")
            }
            return LCAgentToolExecutionOutcome(content: truncateOutput(lines.joined(separator: "\n"), limit: 24_000))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    @MainActor
    private static func executeDumpSearch(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let dumpId = args["dump_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !dumpId.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'dump_id'.", isError: true)
        }
        guard let query = args["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !query.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'query'.", isError: true)
        }
        let scopeRaw = (args["scope"]?.stringValue ?? "all").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let scope = LCDumpSearchScope(rawValue: scopeRaw) ?? .all
        let targetSlug = args["target_slug"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = min(max(1, args["limit"]?.intValue ?? 30), 100)
        let offset = max(0, args["offset"]?.intValue ?? 0)

        do {
            let hits = try await LCDumpStore.shared.searchDump(
                dumpId: dumpId,
                query: query,
                scope: scope,
                targetSlug: (targetSlug?.isEmpty == false) ? targetSlug : nil,
                limit: limit,
                offset: offset
            )

            if hits.isEmpty {
                return LCAgentToolExecutionOutcome(
                    content: "No hits for '\(query)' in dump '\(dumpId)' (scope=\(scope.rawValue), offset=\(offset))."
                )
            }

            let lines = hits.enumerated().map { idx, hit -> String in
                let pathPart = hit.relativeFilePath.map { " | file=\($0)" } ?? ""
                return "[\(offset + idx + 1)] [\(hit.scope.rawValue)/\(hit.targetSlug)] \(hit.title) — \(hit.subtitle)\(pathPart)"
            }
            let header = "Dump '\(dumpId)' search hits (\(hits.count), offset=\(offset), scope=\(scope.rawValue)):"
            return LCAgentToolExecutionOutcome(content: truncateOutput(header + "\n" + lines.joined(separator: "\n")))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    @MainActor
    private static func executeDumpReadFile(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let dumpId = args["dump_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !dumpId.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'dump_id'.", isError: true)
        }
        guard let relPath = args["relative_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !relPath.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'relative_path'.", isError: true)
        }
        let startLine = max(1, args["start_line"]?.intValue ?? 1)
        let maxLines = min(max(1, args["max_lines"]?.intValue ?? 200), 400)

        do {
            let content = try await LCDumpStore.shared.readRelativeTextFile(
                dumpId: dumpId,
                relativePath: relPath,
                maxLines: maxLines,
                startLine: startLine
            )
            let header = "Dump '\(dumpId)' file '\(relPath)' (start_line=\(startLine), max_lines=\(maxLines)):\n"
            return LCAgentToolExecutionOutcome(content: truncateOutput(header + content))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    @MainActor
    private static func executeDumpDiff(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let oldId = args["old_dump_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !oldId.isEmpty,
              let newId = args["new_dump_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !newId.isEmpty else {
            return LCAgentToolExecutionOutcome(
                content: "Missing required parameters 'old_dump_id' and 'new_dump_id'.",
                isError: true
            )
        }

        do {
            let diff = try await LCDumpStore.shared.diffDumps(oldDumpId: oldId, newDumpId: newId)
            let summary = """
            Structural diff: \(diff.oldDumpId) -> \(diff.newDumpId)
            - ObjC classes: +\(diff.addedObjCClasses.count) / -\(diff.removedObjCClasses.count)
            - Swift types: +\(diff.addedSwiftTypes.count) / -\(diff.removedSwiftTypes.count)
            - Entitlements: +\(diff.addedEntitlements.count) / -\(diff.removedEntitlements.count)
            - Dylibs: +\(diff.addedDylibs.count) / -\(diff.removedDylibs.count)

            \(diff.markdownReport)
            """
            return LCAgentToolExecutionOutcome(content: truncateOutput(summary, limit: 24_000))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    @MainActor
    private static func executeDumpWriteNote(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let dumpId = args["dump_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !dumpId.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'dump_id'.", isError: true)
        }
        guard let content = args["content"]?.stringValue else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'content'.", isError: true)
        }
        let fileName = args["file_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (fileName?.isEmpty == false) ? fileName! : "findings.md"
        let append = args["append"]?.boolValue ?? true
        let explicitBookmarks = args["bookmarks"]?.arrayValue

        do {
            try await LCDumpStore.shared.saveNote(
                dumpId: dumpId,
                fileName: resolvedName,
                content: content,
                append: append
            )
            let savedBookmarks = await Task.detached(priority: .utility) {
                LCAgentContextCompactor.mergeBookmarksForDump(
                    dumpId: dumpId,
                    noteContent: content,
                    explicitBookmarks: explicitBookmarks
                )
            }.value
            let bmSuffix = savedBookmarks > 0 ? " Merged \(savedBookmarks) RE bookmark(s) into notes/re_bookmarks.json." : ""
            return LCAgentToolExecutionOutcome(
                content: "\(append ? "Appended to" : "Saved") note 'notes/\(resolvedName)' in dump '\(dumpId)'.\(bmSuffix)"
            )
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    // MARK: - Docs, Memory & Human-in-the-loop Tool Implementations

    private static func executeAppleDocsLookup(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let rawPath = args["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'path'.", isError: true)
        }

        guard let normalized = normalizeAppleDocPath(rawPath) else {
            return LCAgentToolExecutionOutcome(
                content: "Invalid Apple documentation path '\(rawPath)'. Example paths: 'swiftui/view', 'foundation/urlsession'.",
                isError: true
            )
        }

        guard let url = URL(string: "https://developer.apple.com/tutorials/data/documentation/\(normalized).json") else {
            return LCAgentToolExecutionOutcome(
                content: "Could not construct Apple DocC URL for '\(normalized)'.",
                isError: true
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("LiveContainerStudio/1.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 404 {
                    return LCAgentToolExecutionOutcome(
                        content: "Apple documentation not found for '\(normalized)' (HTTP 404). Check lowercase framework/symbol spelling (e.g., 'swiftui/navigationstack', 'uikit/uiviewcontroller').",
                        isError: true
                    )
                }
                if !(200...299).contains(http.statusCode) {
                    return LCAgentToolExecutionOutcome(
                        content: "Apple documentation request failed with HTTP \(http.statusCode) for '\(normalized)'.",
                        isError: true
                    )
                }
            }

            let markdown = formatAppleDocCJSON(data: data, docPath: normalized)
            return LCAgentToolExecutionOutcome(content: truncateUTF8Bytes(markdown, maxBytes: maxAppleDocsBytes))
        } catch {
            return LCAgentToolExecutionOutcome(
                content: "Failed to fetch Apple docs for '\(normalized)': \(error.localizedDescription)",
                isError: true
            )
        }
    }

    private static func executeUpdateProjectNotes(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        let action = (args["action"]?.stringValue ?? "read").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        do {
            let notesURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: "agent/notes.md")
            let fm = FileManager.default

            switch action {
            case "read":
                guard fm.fileExists(atPath: notesURL.path) else {
                    return LCAgentToolExecutionOutcome(content: "(agent/notes.md is currently empty)")
                }
                let text = (try? String(contentsOf: notesURL, encoding: .utf8)) ?? ""
                return LCAgentToolExecutionOutcome(content: text.isEmpty ? "(agent/notes.md is currently empty)" : truncateOutput(text))

            case "write", "append":
                guard let content = args["content"]?.stringValue else {
                    return LCAgentToolExecutionOutcome(
                        content: "Missing required parameter 'content' for action '\(action)'.",
                        isError: true
                    )
                }
                try fm.createDirectory(at: notesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let verifiedURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: "agent/notes.md")
                let existing = (try? String(contentsOf: verifiedURL, encoding: .utf8)) ?? ""
                let finalContent: String
                if action == "append" && !existing.isEmpty {
                    let sep = existing.hasSuffix("\n") ? "\n" : "\n\n"
                    finalContent = existing + sep + content
                } else {
                    finalContent = content
                }
                try finalContent.write(to: verifiedURL, atomically: true, encoding: .utf8)
                LCStudioProjectStore.touchProjectUpdatedAt(id: projectId)
                return LCAgentToolExecutionOutcome(
                    content: "\(action == "append" ? "Appended to" : "Updated") agent/notes.md (\(finalContent.utf8.count) bytes)."
                )

            default:
                return LCAgentToolExecutionOutcome(
                    content: "Invalid action '\(action)'. Allowed values: 'read', 'write', 'append'.",
                    isError: true
                )
            }
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    private static func executeAskUser(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        guard let rawQuestions = args["questions"]?.arrayValue, !rawQuestions.isEmpty else {
            return LCAgentToolExecutionOutcome(
                content: "ask_user requires a non-empty 'questions' array (1 to 4 questions).",
                isError: true
            )
        }

        var parsed: [LCAgentQuestion] = []
        for (idx, item) in rawQuestions.prefix(4).enumerated() {
            guard let dict = item.objectValue,
                  let prompt = dict["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !prompt.isEmpty else {
                continue
            }
            let explicitId = dict["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let questionId = (explicitId?.isEmpty == false) ? explicitId! : "q\(idx + 1)"
            let options = (dict["options"]?.arrayValue ?? []).compactMap {
                $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
            let allowFreeText = dict["allow_free_text"]?.boolValue ?? true

            parsed.append(LCAgentQuestion(
                id: questionId,
                prompt: prompt,
                options: options,
                allowFreeText: allowFreeText
            ))
        }

        guard !parsed.isEmpty else {
            return LCAgentToolExecutionOutcome(
                content: "ask_user could not parse any valid question with a non-empty 'prompt'.",
                isError: true
            )
        }

        return LCAgentToolExecutionOutcome(
            content: "Waiting for user answers to \(parsed.count) question(s).",
            isError: false,
            pendingQuestions: parsed
        )
    }

    // MARK: - Apple DocC Formatting Helpers

    private static func normalizeAppleDocPath(_ raw: String) -> String? {
        var working = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = URL(string: working), let host = parsed.host,
           host.lowercased().contains("developer.apple.com") {
            working = parsed.path
        }
        working = working.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if working.lowercased().hasPrefix("tutorials/data/documentation/") {
            working = String(working.dropFirst("tutorials/data/documentation/".count))
        } else if working.lowercased().hasPrefix("documentation/") {
            working = String(working.dropFirst("documentation/".count))
        }
        if working.lowercased().hasSuffix(".json") {
            working = String(working.dropLast(".json".count))
        }
        working = working.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        guard !working.isEmpty,
              !working.contains(".."),
              !working.contains("?"),
              !working.contains("#"),
              !working.contains("\\") else {
            return nil
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/-_().,:"))
        guard working.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return nil
        }
        return working
    }

    private static func formatAppleDocCJSON(data: Data, docPath: String) -> String {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return "Unable to parse Apple DocC JSON for '\(docPath)'."
        }

        let metadata = root["metadata"] as? [String: Any] ?? [:]
        let title = (metadata["title"] as? String) ?? docPath
        let roleHeading = metadata["roleHeading"] as? String
        let references = root["references"] as? [String: [String: Any]] ?? [:]

        var lines: [String] = []
        if let roleHeading, !roleHeading.isEmpty {
            lines.append("# \(title) (\(roleHeading))")
        } else {
            lines.append("# \(title)")
        }
        lines.append("URL: https://developer.apple.com/documentation/\(docPath)")

        if let platforms = metadata["platforms"] as? [[String: Any]], !platforms.isEmpty {
            let platStrs = platforms.compactMap { plat -> String? in
                guard let name = plat["name"] as? String else { return nil }
                let ver = plat["introducedAt"] as? String
                let deprecated = (plat["deprecated"] as? Bool) == true ? " (deprecated)" : ""
                return ver.map { "\(name) \($0)+\(deprecated)" } ?? "\(name)\(deprecated)"
            }
            if !platStrs.isEmpty {
                lines.append("Availability: \(platStrs.joined(separator: ", "))")
            }
        }

        if let abstract = root["abstract"] as? [[String: Any]] {
            let summaryText = flattenDocCInline(abstract, references: references).trimmingCharacters(in: .whitespacesAndNewlines)
            if !summaryText.isEmpty {
                lines.append("")
                lines.append(summaryText)
            }
        }

        if let sections = root["primaryContentSections"] as? [[String: Any]] {
            for section in sections {
                let kind = (section["kind"] as? String) ?? ""
                switch kind {
                case "declarations":
                    if let declarations = section["declarations"] as? [[String: Any]] {
                        var declBlocks: [String] = []
                        for decl in declarations {
                            if let tokens = decl["tokens"] as? [[String: Any]] {
                                let text = tokens.compactMap { $0["text"] as? String }.joined()
                                if !text.isEmpty {
                                    declBlocks.append(text)
                                }
                            }
                        }
                        if !declBlocks.isEmpty {
                            lines.append("")
                            lines.append("## Declaration")
                            lines.append("```swift")
                            lines.append(declBlocks.joined(separator: "\n"))
                            lines.append("```")
                        }
                    }

                case "parameters":
                    if let params = section["parameters"] as? [[String: Any]], !params.isEmpty {
                        lines.append("")
                        lines.append("## Parameters")
                        for param in params {
                            let pName = (param["name"] as? String) ?? "param"
                            let pContent = flattenDocCContentBlocks(
                                param["content"] as? [[String: Any]] ?? [],
                                references: references
                            )
                            lines.append("- `\(pName)`: \(pContent)")
                        }
                    }

                case "content":
                    let blockText = flattenDocCContentBlocks(
                        section["content"] as? [[String: Any]] ?? [],
                        references: references
                    )
                    if !blockText.isEmpty {
                        lines.append("")
                        lines.append("## Overview")
                        lines.append(blockText)
                    }

                default:
                    break
                }
            }
        }

        if let topics = root["topicSections"] as? [[String: Any]], !topics.isEmpty {
            lines.append("")
            lines.append("## Topics")
            for topic in topics.prefix(8) {
                if let topicTitle = topic["title"] as? String, !topicTitle.isEmpty {
                    lines.append("### \(topicTitle)")
                }
                let ids = (topic["identifiers"] as? [String]) ?? []
                for identifier in ids.prefix(12) {
                    if let ref = references[identifier] {
                        let refTitle = (ref["title"] as? String) ?? identifier
                        let refAbstract = flattenDocCInline(
                            ref["abstract"] as? [[String: Any]] ?? [],
                            references: references
                        ).trimmingCharacters(in: .whitespacesAndNewlines)
                        let urlSuffix = (ref["url"] as? String).map { " (`\($0)`)" } ?? ""
                        if refAbstract.isEmpty {
                            lines.append("- \(refTitle)\(urlSuffix)")
                        } else {
                            lines.append("- \(refTitle)\(urlSuffix): \(refAbstract)")
                        }
                    } else {
                        lines.append("- \(identifier)")
                    }
                }
            }
        }

        return lines.joined(separator: "\n")
    }

    private static func flattenDocCInline(
        _ nodes: [[String: Any]],
        references: [String: [String: Any]]
    ) -> String {
        var result = ""
        for node in nodes {
            let type = (node["type"] as? String) ?? ""
            switch type {
            case "text":
                result += (node["text"] as? String) ?? ""
            case "codeVoice":
                if let code = node["code"] as? String {
                    result += "`\(code)`"
                }
            case "reference":
                if let id = node["identifier"] as? String,
                   let ref = references[id],
                   let title = ref["title"] as? String {
                    result += "`\(title)`"
                } else if let text = node["text"] as? String {
                    result += text
                }
            case "emphasis", "strong", "newTerm":
                if let inner = node["inlineContent"] as? [[String: Any]] {
                    result += flattenDocCInline(inner, references: references)
                }
            default:
                if let text = node["text"] as? String {
                    result += text
                } else if let inner = node["inlineContent"] as? [[String: Any]] {
                    result += flattenDocCInline(inner, references: references)
                }
            }
        }
        return result
    }

    private static func flattenDocCContentBlocks(
        _ blocks: [[String: Any]],
        references: [String: [String: Any]]
    ) -> String {
        var parts: [String] = []
        for block in blocks {
            let type = (block["type"] as? String) ?? ""
            switch type {
            case "heading":
                if let text = block["text"] as? String {
                    parts.append("### \(text)")
                }
            case "paragraph":
                if let inline = block["inlineContent"] as? [[String: Any]] {
                    let text = flattenDocCInline(inline, references: references).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { parts.append(text) }
                }
            case "codeListing":
                if let codeLines = block["code"] as? [String] {
                    let lang = (block["syntax"] as? String) ?? "swift"
                    parts.append("```\(lang)\n\(codeLines.joined(separator: "\n"))\n```")
                }
            case "unorderedList", "orderedList":
                if let items = block["items"] as? [[String: Any]] {
                    for item in items {
                        let sub = flattenDocCContentBlocks(
                            item["content"] as? [[String: Any]] ?? [],
                            references: references
                        )
                        if !sub.isEmpty {
                            parts.append("- \(sub)")
                        }
                    }
                }
            case "aside":
                let style = (block["style"] as? String)?.capitalized ?? "Note"
                let sub = flattenDocCContentBlocks(
                    block["content"] as? [[String: Any]] ?? [],
                    references: references
                )
                if !sub.isEmpty {
                    parts.append("> **\(style):** \(sub)")
                }
            default:
                break
            }
        }
        return parts.joined(separator: "\n\n")
    }

    // MARK: - General Helpers

    private static func schema(
        properties: [String: LCJSONValue],
        required: [String]
    ) -> [String: LCJSONValue] {
        var dict: [String: LCJSONValue] = [
            "type": .string("object"),
            "properties": .object(properties)
        ]
        if !required.isEmpty {
            dict["required"] = .array(required.map { .string($0) })
        }
        return dict
    }

    private static func prop(_ type: String, _ description: String) -> LCJSONValue {
        .object([
            "type": .string(type),
            "description": .string(description)
        ])
    }

    private static func findExactRanges(of needle: String, in haystack: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var searchStart = haystack.startIndex
        while searchStart < haystack.endIndex,
              let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            ranges.append(range)
            searchStart = range.upperBound
        }
        return ranges
    }

    static func truncateOutput(_ text: String, limit: Int = maxToolOutputChars) -> String {
        guard text.count > limit else { return text }
        let kept = String(text.prefix(limit))
        return "\(kept)\n… [truncated \(text.count - limit) chars]"
    }

    private static func truncateUTF8Bytes(_ text: String, maxBytes: Int, label: String? = nil) -> String {
        let utf8 = text.utf8
        guard utf8.count > maxBytes else { return text }
        let resolvedLabel = label ?? "\(max(1, maxBytes / 1024)) KB"
        let suffix = "\n… [truncated to \(resolvedLabel)]"
        let targetBudget = max(0, maxBytes - suffix.utf8.count)
        var currentIndex = text.startIndex
        var byteCount = 0
        while currentIndex < text.endIndex {
            let nextIndex = text.index(after: currentIndex)
            let charBytes = text[currentIndex..<nextIndex].utf8.count
            if byteCount + charBytes > targetBudget {
                break
            }
            byteCount += charBytes
            currentIndex = nextIndex
        }
        return String(text[..<currentIndex]) + suffix
    }
}
