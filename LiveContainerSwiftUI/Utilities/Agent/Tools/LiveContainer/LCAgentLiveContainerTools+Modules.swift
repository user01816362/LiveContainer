//
//  LCAgentLiveContainerTools+Modules.swift
//  LiveContainerSwiftUI
//
//  Modules listing (`modules_list`) and shared module target resolution/signing helpers.
//

import Foundation

extension LCAgentLiveContainerTools {
    static let protectedModuleNames: Set<String> = [
        "moduleloader.dylib",
        "tweakloader.dylib",
        "moduleinfo.plist",
        "tweakinfo.plist"
    ]
    static let disabledSuffix = ".disabled"

    // MARK: - 14. modules_list

    static func executeModulesList(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let folderArg = trimmedArg(args, "folder")
        let includeShared = args["include_shared"]?.boolValue ?? false
        if !folderArg.isEmpty && !isSafeSingleComponent(folderArg) {
            return errorOutcome("Invalid module folder name '\(folderArg)'.")
        }

        let assignedAppsByFolder: [String: [String]] = await MainActor.run {
            var map: [String: [String]] = [:]
            let model = DataManager.shared.model
            let apps = model.isHiddenAppUnlocked ? (model.apps + model.hiddenApps) : model.apps
            for app in apps {
                if let folder = app.uiModuleFolder, !folder.isEmpty {
                    map[folder, default: []].append("\(app.displayName) (\(app.bundleIdentifier))")
                }
            }
            return map
        }

        let output: ToolResolution<String> = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var lines: [String] = []
            var privateFound = true

            if folderArg.isEmpty {
                let baseURL = LCPath.modulePath
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: baseURL.path, isDirectory: &isDir), isDir.boolValue {
                    lines.append("LiveContainer Modules (Global root: Modules/):")
                    Self.appendModuleDirectoryListing(at: baseURL, assignedAppsByFolder: assignedAppsByFolder, to: &lines)
                } else {
                    lines.append("Modules directory is currently empty (no private modules installed yet).")
                }
            } else {
                let enabledURL = LCPath.modulePath.appendingPathComponent(folderArg, isDirectory: true)
                let disabledURL = LCPath.modulePath.appendingPathComponent(folderArg + Self.disabledSuffix, isDirectory: true)
                let baseURL: URL?
                if fm.fileExists(atPath: enabledURL.path) {
                    baseURL = enabledURL
                } else if fm.fileExists(atPath: disabledURL.path) {
                    baseURL = disabledURL
                } else {
                    baseURL = nil
                }
                if let baseURL {
                    let assigned = assignedAppsByFolder[folderArg] ?? []
                    let assignedText = assigned.isEmpty ? "none" : assigned.joined(separator: ", ")
                    lines.append("Module Folder 'Modules/\(baseURL.lastPathComponent)/' (assigned apps: \(assignedText)):")
                    Self.appendModuleDirectoryListing(at: baseURL, assignedAppsByFolder: assignedAppsByFolder, to: &lines)
                } else {
                    privateFound = false
                }
            }

            if includeShared {
                let privRoot = LCPath.modulePath.standardizedFileURL.path
                let sharedRoot = LCPath.lcGroupModulePath.standardizedFileURL.path
                let sharedPrefix = sharedRoot.hasSuffix("/") ? sharedRoot : sharedRoot + "/"
                if privRoot == sharedRoot {
                    if !privateFound {
                        return .failure(Self.errorOutcome("Module folder '\(folderArg)' was not found in Modules/."))
                    }
                    lines.append("")
                    lines.append("Shared App Group Modules: (same path as private Modules/ — no separate App Group)")
                } else {
                    let discovered = LCModuleDependencyResolver.discoverLiveContainerModules(
                        appModuleFolder: folderArg.isEmpty ? nil : folderArg
                    )
                    let sharedSections = discovered.filter { section in
                        let path = section.folderPath
                        let isUnderShared = (path == sharedRoot || path.hasPrefix(sharedPrefix))
                        guard isUnderShared else { return false }
                        if !folderArg.isEmpty {
                            return section.isAppFolder
                                || URL(fileURLWithPath: path).lastPathComponent.caseInsensitiveCompare(folderArg) == .orderedSame
                        }
                        return true
                    }
                    if !privateFound && sharedSections.isEmpty {
                        return .failure(Self.errorOutcome("Module folder '\(folderArg)' was not found in private or shared Modules/."))
                    }
                    if !lines.isEmpty { lines.append("") }
                    lines.append("Shared App Group Modules (\(sharedSections.count) section(s)):")
                    if sharedSections.isEmpty {
                        lines.append("  (none)")
                    } else {
                        for section in sharedSections {
                            lines.append("  Section: \(section.title) (\(section.urls.count) item(s))")
                            for itemURL in section.urls {
                                let rawName = itemURL.lastPathComponent
                                let isEnabled = !rawName.hasSuffix(Self.disabledSuffix)
                                let displayName = isEnabled ? rawName : String(rawName.dropLast(Self.disabledSuffix.count))
                                let isFramework = displayName.lowercased().hasSuffix(".framework")
                                let isDylib = displayName.lowercased().hasSuffix(".dylib")
                                let size = (try? lcCalculateItemSize(at: itemURL)) ?? 0
                                let kindTag = isFramework ? "FRAMEWORK" : (isDylib ? "DYLIB" : "FILE")
                                let sig = (isDylib || isFramework) ? " | signed=\(Self.signatureSummary(for: itemURL, isFramework: isFramework))" : ""
                                lines.append("    - [SHARED \(kindTag)] \(displayName) | enabled=\(isEnabled) | size=\(Self.formatBytes(size))\(sig)")
                            }
                        }
                    }
                }
            } else if !privateFound {
                return .failure(Self.errorOutcome("Module folder '\(folderArg)' was not found in Modules/."))
            }

            return .success(lines.joined(separator: "\n"))
        }.value

        switch output {
        case .success(let text):
            return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(text))
        case .failure(let err):
            return err
        }
    }

    private static func appendModuleDirectoryListing(
        at baseURL: URL,
        assignedAppsByFolder: [String: [String]],
        to lines: inout [String]
    ) {
        let fm = FileManager.default
        let rawEntries = (try? fm.contentsOfDirectory(atPath: baseURL.path))?.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        } ?? []

        var folders: [String] = []
        var items: [String] = []

        for rawName in rawEntries {
            let lowerRaw = rawName.lowercased()
            if lowerRaw == "moduleinfo.plist" || lowerRaw == "tweakinfo.plist" || rawName == ".DS_Store" {
                continue
            }
            let itemURL = baseURL.appendingPathComponent(rawName)
            var childIsDir: ObjCBool = false
            guard fm.fileExists(atPath: itemURL.path, isDirectory: &childIsDir) else { continue }

            let isEnabled = !rawName.hasSuffix(disabledSuffix)
            let displayName = isEnabled ? rawName : String(rawName.dropLast(disabledSuffix.count))
            let isFramework = childIsDir.boolValue && displayName.lowercased().hasSuffix(".framework")
            let isDylib = !childIsDir.boolValue && displayName.lowercased().hasSuffix(".dylib")
            let size = (try? lcCalculateItemSize(at: itemURL)) ?? 0

            if childIsDir.boolValue && !isFramework {
                let subCount = ((try? fm.contentsOfDirectory(atPath: itemURL.path)) ?? [])
                    .filter {
                        let lower = $0.lowercased()
                        return lower != "moduleinfo.plist" && lower != "tweakinfo.plist" && $0 != ".DS_Store"
                    }.count
                let assigned = assignedAppsByFolder[displayName] ?? []
                let assignedText = assigned.isEmpty ? "none" : assigned.joined(separator: ", ")
                folders.append("- [FOLDER] \(displayName) | enabled=\(isEnabled) | items=\(subCount) | size=\(formatBytes(size)) | assigned_apps=[\(assignedText)]")
            } else if isDylib || isFramework {
                let kindTag = isFramework ? "FRAMEWORK" : "DYLIB"
                let sigStatus = signatureSummary(for: itemURL, isFramework: isFramework)
                let lowerDisplay = displayName.lowercased()
                let protectedTag = (lowerDisplay == "moduleloader.dylib" || lowerDisplay == "tweakloader.dylib") ? " [SYSTEM_LOADER]" : ""
                items.append("- [\(kindTag)] \(displayName) | enabled=\(isEnabled) | size=\(formatBytes(size)) | signed=\(sigStatus)\(protectedTag)")
            } else {
                items.append("- [FILE] \(displayName) | enabled=\(isEnabled) | size=\(formatBytes(size))")
            }
        }

        if !folders.isEmpty {
            lines.append("Folders (\(folders.count)):")
            lines.append(contentsOf: folders)
        }
        if !items.isEmpty {
            lines.append("Modules & Files (\(items.count)):")
            lines.append(contentsOf: items)
        }
        if folders.isEmpty && items.isEmpty {
            lines.append("  (empty)")
        }
    }

    static func isTopLevelModuleDirectory(_ target: ResolvedModuleTarget, fileManager fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: target.actualURL.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        return !target.displayName.lowercased().hasSuffix(".framework")
            && target.parentURL.standardizedFileURL.path == LCPath.modulePath.standardizedFileURL.path
    }

    static func nextAvailableCopyURL(for proposedURL: URL, isDirectory: Bool) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: proposedURL.path) else {
            return proposedURL
        }
        let rawName = proposedURL.lastPathComponent
        let isDisabled = rawName.hasSuffix(disabledSuffix)
        let activeName = isDisabled ? String(rawName.dropLast(disabledSuffix.count)) : rawName
        let activeURL = URL(fileURLWithPath: activeName)
        let ext = activeURL.pathExtension
        let base = activeURL.deletingPathExtension().lastPathComponent
        let parent = proposedURL.deletingLastPathComponent()
        let suffix = isDisabled ? disabledSuffix : ""
        var index = 2
        while true {
            let candidateName = ext.isEmpty ? "\(base)-\(index)\(suffix)" : "\(base)-\(index).\(ext)\(suffix)"
            let candidate = parent.appendingPathComponent(candidateName, isDirectory: isDirectory)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            index += 1
        }
    }

    struct ResolvedModuleTarget {
        let actualURL: URL
        let parentURL: URL
        let displayName: String
        let isEnabled: Bool
    }

    static func resolveModuleTargetURL(folder: String, name: String) -> ResolvedModuleTarget? {
        let fm = FileManager.default

        if !name.isEmpty {
            guard isSafeSingleComponent(name) else { return nil }
            let parentURL: URL
            if folder.isEmpty {
                parentURL = LCPath.modulePath
            } else {
                guard isSafeSingleComponent(folder) else { return nil }
                let enabledDir = LCPath.modulePath.appendingPathComponent(folder, isDirectory: true)
                let disabledDir = LCPath.modulePath.appendingPathComponent(folder + disabledSuffix, isDirectory: true)
                if fm.fileExists(atPath: enabledDir.path) {
                    parentURL = enabledDir
                } else if fm.fileExists(atPath: disabledDir.path) {
                    parentURL = disabledDir
                } else {
                    return nil
                }
            }

            let baseName = name.hasSuffix(disabledSuffix) ? String(name.dropLast(disabledSuffix.count)) : name
            let enabledURL = parentURL.appendingPathComponent(baseName)
            let disabledURL = parentURL.appendingPathComponent(baseName + disabledSuffix)
            if fm.fileExists(atPath: enabledURL.path) {
                return ResolvedModuleTarget(actualURL: enabledURL, parentURL: parentURL, displayName: baseName, isEnabled: true)
            }
            if fm.fileExists(atPath: disabledURL.path) {
                return ResolvedModuleTarget(actualURL: disabledURL, parentURL: parentURL, displayName: baseName, isEnabled: false)
            }
            return nil
        }

        guard !folder.isEmpty, isSafeSingleComponent(folder) else { return nil }
        let baseName = folder.hasSuffix(disabledSuffix) ? String(folder.dropLast(disabledSuffix.count)) : folder
        let enabledURL = LCPath.modulePath.appendingPathComponent(baseName, isDirectory: true)
        let disabledURL = LCPath.modulePath.appendingPathComponent(baseName + disabledSuffix, isDirectory: true)
        if fm.fileExists(atPath: enabledURL.path) {
            return ResolvedModuleTarget(actualURL: enabledURL, parentURL: LCPath.modulePath, displayName: baseName, isEnabled: true)
        }
        if fm.fileExists(atPath: disabledURL.path) {
            return ResolvedModuleTarget(actualURL: disabledURL, parentURL: LCPath.modulePath, displayName: baseName, isEnabled: false)
        }
        return nil
    }

    @MainActor
    static func syncModuleFoldersAndNotify() {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: LCPath.modulePath.path)) ?? []
        var folders: [String] = []
        for rawName in names {
            let lowerRaw = rawName.lowercased()
            guard lowerRaw != "moduleinfo.plist", lowerRaw != "tweakinfo.plist", rawName != ".DS_Store" else { continue }
            let url = LCPath.modulePath.appendingPathComponent(rawName)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let displayName = rawName.hasSuffix(disabledSuffix)
                ? String(rawName.dropLast(disabledSuffix.count))
                : rawName
            let lowerDisplay = displayName.lowercased()
            guard !lowerDisplay.hasSuffix(".framework"),
                  lowerDisplay != "moduleloader.dylib",
                  lowerDisplay != "tweakloader.dylib" else {
                continue
            }
            folders.append(displayName)
        }
        folders.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let model = DataManager.shared.model
        if model.moduleFolderNames != folders {
            model.moduleFolderNames = folders
        }
        NotificationCenter.default.post(name: LCModuleInstallService.modulesNotificationName, object: nil)
    }

    static func signatureSummary(for itemURL: URL, isFramework: Bool) -> String {
        let execURL: URL?
        if isFramework {
            execURL = Bundle(url: itemURL)?.executableURL
                ?? LCBoundedFileReader.resolveMachOExecutableURL(for: itemURL)
        } else {
            execURL = itemURL
        }
        guard let execURL else { return "no_executable" }
        let valid = execURL.path.withCString { checkCodeSignature($0) }
        return valid ? "valid" : "unsigned_or_invalid"
    }
}
