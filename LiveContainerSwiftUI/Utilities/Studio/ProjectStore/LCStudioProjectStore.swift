//
//  LCStudioProjectStore.swift
//  LiveContainerSwiftUI
//
//  Studio project store metadata, creation, build settings, deletion, and validation helpers.
//

import Foundation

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
    static var rootURL: URL {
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

    static func isSafeSingleComponent(_ value: String) -> Bool {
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

    static func makeSlug(from name: String) -> String {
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

    static func saveProjectInfo(_ info: LCStudioProjectInfo, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(info)
        try data.write(to: url, options: .atomic)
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

    static func isValidBundleIdentifier(_ value: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        guard !value.isEmpty,
              !value.hasPrefix("."),
              !value.hasSuffix("."),
              !value.contains("..") else {
            return false
        }
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}
