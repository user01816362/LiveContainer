//
//  LCBuilderNewFileSheet.swift
//  LiveContainerSwiftUI
//
//  New file creation sheet with language presets, safe workspace file I/O
//  helpers backed by `LCStudioProjectStore.resolveSafePath`, and `@Observable`
//  editor buffer session state for the Builder Editor tab.
//

import Observation
import SwiftUI

enum LCBuilderWorkspaceIO {
    static func readTextFile(projectId: String, relativePath: String) throws -> String {
        let url = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relativePath)
        guard let text = String(data: try Data(contentsOf: url), encoding: .utf8), !text.contains("\0") else {
            throw LCStudioProjectStoreError.ioFailed("Binary or non-UTF-8 file cannot be edited as text.")
        }
        return text
    }

    static func writeTextFile(projectId: String, relativePath: String, content: String) throws {
        let url = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        LCStudioProjectStore.touchProjectUpdatedAt(id: projectId)
    }

    static func deleteFile(projectId: String, relativePath: String) throws {
        guard relativePath.lowercased() != "project.json" else { throw LCStudioProjectStoreError.unsafeRelativePath(relativePath) }
        try FileManager.default.removeItem(at: try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relativePath))
        LCStudioProjectStore.touchProjectUpdatedAt(id: projectId)
    }

    static func renameFile(projectId: String, from sourcePath: String, to destinationPath: String) throws {
        let srcURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: sourcePath)
        let dstURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: destinationPath)
        guard !FileManager.default.fileExists(atPath: dstURL.path) else { throw LCStudioProjectStoreError.ioFailed("A file already exists at '\(destinationPath)'.") }
        try FileManager.default.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: srcURL, to: dstURL)
        LCStudioProjectStore.touchProjectUpdatedAt(id: projectId)
    }

    static func filePrompt(project: LCStudioProjectInfo, filePath: String?) -> String {
        filePath.map { "Inspect `\($0)` in project \"\(project.name)\" and help me improve or debug it." } ?? "Help me work on project \"\(project.name)\"."
    }

    static func selectionPrompt(project: LCStudioProjectInfo, filePath: String, code: String, startLine: Int, endLine: Int) -> String {
        let range = startLine == endLine ? "L\(startLine)" : "L\(startLine)-L\(endLine)"
        return "In project \"\(project.name)\", inspect `\(filePath)` (\(range)):\n```\n\(code)\n```\nExplain or help me improve this selection."
    }

    static func diagnosticsPrompt(project: LCStudioProjectInfo, diagnostics: [LCStudioDiagnostic]) -> String {
        let lines = diagnostics.prefix(10).map { "- [\($0.severity.rawValue)] \($0.locationText.map { "\($0): " } ?? "")\($0.message)" }
        return "Fix the build errors in project \"\(project.name)\":\n\(lines.joined(separator: "\n"))"
    }

    static func severityByFile(from diagnostics: [LCStudioDiagnostic]) -> [String: LCStudioDiagnosticSeverity] {
        diagnostics.reduce(into: [:]) { map, diag in
            guard let path = diag.filePath, !path.isEmpty else { return }
            if map[path] == nil || diag.severity == .error || (diag.severity == .warning && map[path] == .note) { map[path] = diag.severity }
        }
    }
}

@MainActor
@Observable
final class LCBuilderEditorBufferState {
    var loadedProjectId: String?
    var openFiles: [String] = []
    var activeFilePath: String?
    var editorContent = ""
    var savedContentByFile: [String: String] = [:]
    var dirtyBuffers: [String: String] = [:]
    var settings = LCStudioBuildSettings()
    var statusToast: String?
    var errorMessage: String?

    var dirtyFilePaths: Set<String> {
        var set = Set(dirtyBuffers.keys)
        if let activeFilePath, editorContent != (savedContentByFile[activeFilePath] ?? "") { set.insert(activeFilePath) }
        return set
    }

    func updateBufferForActiveEdit(_ newValue: String) {
        guard let activeFilePath else { return }
        if newValue == (savedContentByFile[activeFilePath] ?? "") { dirtyBuffers.removeValue(forKey: activeFilePath) }
        else { dirtyBuffers[activeFilePath] = newValue }
    }

    func syncProject(to projectId: String?, buildManager: LCStudioBuildManager) {
        guard loadedProjectId != projectId else { return }
        flushDirtyBuffers()
        dirtyBuffers.removeAll(); savedContentByFile.removeAll()
        activeFilePath = nil; editorContent = ""; loadedProjectId = projectId
        guard let projectId else { openFiles = []; settings = LCStudioBuildSettings(); return }
        settings = buildManager.loadSettings(for: projectId)
        let files = LCStudioProjectStore.listRelativeFiles(projectId: projectId)
        openFiles = Array(files.prefix(6))
        if let first = files.first(where: { $0.hasSuffix("ContentView.swift") || $0.hasSuffix("ModuleEntry.swift") }) ?? files.first {
            openFile(first, projectId: projectId)
        }
    }

    func openFile(_ path: String, projectId: String?) {
        guard let projectId else { return }
        if let current = activeFilePath, current != path {
            if editorContent != (savedContentByFile[current] ?? "") { dirtyBuffers[current] = editorContent }
            else { dirtyBuffers.removeValue(forKey: current) }
        }
        if !openFiles.contains(path) { openFiles.append(path) }
        if let buffered = dirtyBuffers[path] { activeFilePath = path; editorContent = buffered; return }
        do {
            let text = try LCBuilderWorkspaceIO.readTextFile(projectId: projectId, relativePath: path)
            savedContentByFile[path] = text; activeFilePath = path; editorContent = text
        } catch { statusToast = "Cannot open \((path as NSString).lastPathComponent)" }
    }

    func closeTab(_ path: String, projectId: String?) {
        if dirtyFilePaths.contains(path) { saveFile(path, projectId: projectId) }
        openFiles.removeAll { $0 == path }
        if activeFilePath == path {
            if let next = openFiles.first { openFile(next, projectId: projectId) } else { activeFilePath = nil; editorContent = "" }
        }
    }

    func saveFile(_ path: String, projectId: String?) {
        guard let projectId else { return }
        let content = (path == activeFilePath) ? editorContent : (dirtyBuffers[path] ?? savedContentByFile[path] ?? "")
        do {
            try LCBuilderWorkspaceIO.writeTextFile(projectId: projectId, relativePath: path, content: content)
            savedContentByFile[path] = content; dirtyBuffers.removeValue(forKey: path)
            statusToast = "Saved \((path as NSString).lastPathComponent)"
        } catch { errorMessage = error.localizedDescription }
    }

    func revertFile(_ path: String, projectId: String?) {
        guard let projectId else { return }
        dirtyBuffers.removeValue(forKey: path)
        if let disk = try? LCBuilderWorkspaceIO.readTextFile(projectId: projectId, relativePath: path) {
            savedContentByFile[path] = disk; if activeFilePath == path { editorContent = disk }
            statusToast = "Reverted \((path as NSString).lastPathComponent)"
        }
    }

    func flushDirtyBuffers(showToast: Bool = false) {
        guard let projectId = loadedProjectId else { return }
        var toWrite = dirtyBuffers
        if let activeFilePath, editorContent != (savedContentByFile[activeFilePath] ?? "") { toWrite[activeFilePath] = editorContent }
        guard !toWrite.isEmpty else { return }
        for (path, content) in toWrite {
            if (try? LCBuilderWorkspaceIO.writeTextFile(projectId: projectId, relativePath: path, content: content)) != nil {
                savedContentByFile[path] = content; dirtyBuffers.removeValue(forKey: path)
            }
        }
        if showToast { statusToast = "Saved all files" }
    }

    func reloadActiveFileIfClean(projectId: String?) {
        guard let projectId, let activeFilePath, !dirtyFilePaths.contains(activeFilePath),
              let disk = try? LCBuilderWorkspaceIO.readTextFile(projectId: projectId, relativePath: activeFilePath) else { return }
        savedContentByFile[activeFilePath] = disk; editorContent = disk
    }

    func refreshAfterMutation(projectId: String?, selecting target: String?) {
        guard let projectId else { return }
        let existing = Set(LCStudioProjectStore.listRelativeFiles(projectId: projectId))
        openFiles.removeAll { !existing.contains($0) }
        if let target, existing.contains(target) { openFile(target, projectId: projectId) }
        else if let current = activeFilePath, !existing.contains(current) {
            if let fallback = openFiles.first ?? existing.sorted().first { openFile(fallback, projectId: projectId) }
            else { activeFilePath = nil; editorContent = "" }
        }
    }
}

private enum LCBuilderFilePreset: String, CaseIterable, Identifiable {
    case swiftView = "SwiftUI View", swift = "Swift", objc = "Obj-C (.m)", header = "Header (.h)", cSource = "C (.c)", json = "JSON", markdown = "Markdown"
    var id: String { rawValue }
    var defaultFilename: String {
        switch self {
        case .swiftView: "NewView.swift"
        case .swift: "Helper.swift"
        case .objc: "ModuleHook.m"
        case .header: "Bridge.h"
        case .cSource: "Entry.c"
        case .json: "Config.json"
        case .markdown: "README.md"
        }
    }
    func starterContent(fileName: String) -> String {
        let stem = (fileName as NSString).deletingPathExtension
        let t = stem.isEmpty ? "NewView" : stem
        switch self {
        case .swiftView: return "import SwiftUI\n\nstruct \(t): View {\n    var body: some View { Text(\"\(t)\") }\n}\n"
        case .swift: return "// \(fileName)\n\nimport Foundation\n\n"
        case .objc: return "#import <Foundation/Foundation.h>\n\n__attribute__((constructor))\nstatic void \(t)Init(void) { NSLog(@\"[\(t)] loaded\"); }\n"
        case .header: return "#pragma once\n#include <stdint.h>\n"
        case .cSource: return "#include <stdio.h>\n\n__attribute__((constructor))\nstatic void \(t)_init(void) {}\n"
        case .json: return "{\n}\n"
        case .markdown: return "# \(t)\n\n"
        }
    }
}

struct LCBuilderNewFileSheet: View {
    @Environment(\.dismiss) private var dismiss
    let projectId: String
    let initialFolderPrefix: String
    let onCreated: (String) -> Void

    @State private var selectedPreset: LCBuilderFilePreset = .swiftView
    @State private var relativePath: String
    @State private var errorMessage: String?

    init(projectId: String, initialFolderPrefix: String = "Sources", onCreated: @escaping (String) -> Void) {
        self.projectId = projectId; self.initialFolderPrefix = initialFolderPrefix; self.onCreated = onCreated
        let prefix = initialFolderPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        self._relativePath = State(initialValue: prefix.isEmpty ? "NewView.swift" : "\(prefix)/NewView.swift")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Template") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(LCBuilderFilePreset.allCases) { preset in
                                Button(preset.rawValue) {
                                    selectedPreset = preset
                                    let dir = (relativePath as NSString).deletingLastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                                    relativePath = dir.isEmpty ? preset.defaultFilename : "\(dir)/\(preset.defaultFilename)"
                                }
                                .font(.caption.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 6)
                                .background(selectedPreset == preset ? Color.accentColor.opacity(0.18) : Color(.secondarySystemFill), in: Capsule())
                                .foregroundStyle(selectedPreset == preset ? Color.accentColor : Color.primary)
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                Section {
                    TextField("Sources/MyFile.swift", text: $relativePath)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().font(.subheadline.monospaced())
                } header: { Text("Relative Path") } footer: { Text("Intermediate folders are created automatically inside the project.") }
            }
            .navigationTitle("New File").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Create") { createFile() }.fontWeight(.semibold)
                        .disabled(relativePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .alert("Cannot Create File", item: $errorMessage) { _ in Button("OK", role: .cancel) {} } message: { Text($0) }
        }
    }

    private func createFile() {
        let cleaned = relativePath.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleaned.isEmpty else { errorMessage = "Enter a valid relative file path."; return }
        let lower = cleaned.lowercased()
        if lower == "project.json" || lower == "build-settings.json" || lower == ".build" || lower.hasPrefix(".build/") {
            errorMessage = "'\(cleaned)' is a protected Builder workspace path."; return
        }
        if Set(LCStudioProjectStore.listRelativeFiles(projectId: projectId)).contains(cleaned) {
            errorMessage = "A file already exists at '\(cleaned)'."; return
        }
        do {
            try LCBuilderWorkspaceIO.writeTextFile(projectId: projectId, relativePath: cleaned,
                                                   content: selectedPreset.starterContent(fileName: (cleaned as NSString).lastPathComponent))
            onCreated(cleaned); dismiss()
        } catch { errorMessage = error.localizedDescription }
    }
}
