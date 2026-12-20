//
//  LCStudioProjectStore+TemplatesAndIO.swift
//  LiveContainerSwiftUI
//
//  Studio project cloning, safe file path resolution, directory listing, and starter templates.
//

import Foundation

extension LCStudioProjectStore {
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

    static func makeStarterAppSwift(typePrefix: String, appName: String) -> String {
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

    static func makeStarterContentViewSwift(appName: String, template: String) -> String {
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

    static func makeStarterTestsSwift(typePrefix: String, appName: String) -> String {
        """
        import Foundation

        enum \(typePrefix)SmokeTests {
            static func verifyLaunchTitle() -> Bool {
                return !"\(appName)".isEmpty
            }
        }
        """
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

    static func makeStarterUIKitAppDelegate(appName: String) -> String {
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

    static func makeStarterUIKitSceneDelegate(appName: String) -> String {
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

    static func makeStarterUIKitViewController(appName: String) -> String {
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

    static func makeStarterObjCModuleSource(appName: String, typePrefix: String) -> String {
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

    static func makeStarterCModuleSource(appName: String) -> String {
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

    static func makeStarterFrameworkSwift(typePrefix: String, appName: String) -> String {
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

    static func makeStarterFrameworkHeader(typePrefix: String, appName: String) -> String {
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

    static func makeStarterFrameworkModuleMap(typePrefix: String) -> String {
        """
        framework module \(typePrefix) {
            umbrella header "\(typePrefix).h"
            export *
            module * { export * }
        }
        """
    }

    static func makeStarterMultiTargetContentViewSwift(typePrefix: String, appName: String) -> String {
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

    static func makeStarterMultiTargetModuleHelperSwift(typePrefix: String, appName: String) -> String {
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
