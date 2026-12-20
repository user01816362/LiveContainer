//
//  LCDumpMetadataAndNotesTabs.swift
//  LiveContainerSwiftUI
//
//  Metadata & Categorized Strings tab and Persistent Markdown Notes
//  notebook tab for LCDumpDetailView.
//

import SwiftUI
import UIKit

private enum LCDumpNoteFile: String, CaseIterable, Identifiable, Sendable {
    case findings = "findings.md"
    case readme = "README.md"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .findings: return "Findings"
        case .readme: return "README"
        }
    }
}

private struct LCDumpMetadataFileEntry: Identifiable, Sendable {
    var id: String { relativePath }
    let title: String
    let subtitle: String
    let relativePath: String
    let systemImage: String
    let exists: Bool
    let sizeBytes: Int64?
}

private struct LCDumpMetadataSectionGroup: Identifiable, Sendable {
    let id: String
    let title: String
    let entries: [LCDumpMetadataFileEntry]
}

// MARK: - Tab 4: Metadata & Categorized Strings

struct LCDumpMetadataTabView: View {
    let dumpId: String
    let dumpDirectoryURL: URL
    let targets: [LCDumpTargetManifest]
    @Binding var selectedTargetSlug: String
    let onOpenFile: (String, String) -> Void

    @State private var groups: [LCDumpMetadataSectionGroup] = []
    @State private var isScanning = false

    private var effectiveTargetSlug: String {
        if !selectedTargetSlug.isEmpty {
            return selectedTargetSlug
        }
        return targets.first?.slug ?? ""
    }

    var body: some View {
        VStack(spacing: 0) {
            if targets.count > 1 {
                HStack {
                    LCDumpTargetSelectorMenu(targets: targets, selectedTargetSlug: $selectedTargetSlug)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 6)
            }

            if isScanning && groups.isEmpty {
                ProgressView("Checking metadata files…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(groups) { group in
                        Section(group.title) {
                            ForEach(group.entries) { entry in
                                Button {
                                    onOpenFile(entry.title, entry.relativePath)
                                } label: {
                                    LCDumpMetadataRowView(
                                        title: entry.title,
                                        subtitle: entry.subtitle,
                                        relativePath: entry.relativePath,
                                        systemImage: entry.systemImage,
                                        exists: entry.exists,
                                        sizeBytes: entry.sizeBytes
                                    )
                                }
                                .disabled(!entry.exists)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .task(id: "\(dumpId)|\(effectiveTargetSlug)") {
            await scanMetadataFiles()
        }
    }

    private func scanMetadataFiles() async {
        let baseURL = dumpDirectoryURL
        let slug = effectiveTargetSlug
        isScanning = true
        defer { isScanning = false }

        let scanned = (try? await lcRunOffMain { () -> [LCDumpMetadataSectionGroup] in
            let fm = FileManager.default
            func entry(title: String, subtitle: String, path: String, icon: String) -> LCDumpMetadataFileEntry {
                let fullURL = baseURL.appendingPathComponent(path)
                let exists = fm.fileExists(atPath: fullURL.path)
                let size: Int64? = exists
                    ? ((try? fm.attributesOfItem(atPath: fullURL.path)[.size] as? NSNumber)?.int64Value)
                    : nil
                return LCDumpMetadataFileEntry(
                    title: title,
                    subtitle: subtitle,
                    relativePath: path,
                    systemImage: icon,
                    exists: exists,
                    sizeBytes: size
                )
            }

            var result: [LCDumpMetadataSectionGroup] = [
                LCDumpMetadataSectionGroup(
                    id: "bundle",
                    title: "Bundle & Dump Manifest",
                    entries: [
                        entry(title: "Bundle Info.plist", subtitle: "Parsed Info.plist metadata", path: "bundle/info.json", icon: "info.circle.fill"),
                        entry(title: "Provisioning Profile", subtitle: "Embedded mobileprovision summary", path: "bundle/mobileprovision.json", icon: "signature"),
                        entry(title: "Dump Summary", subtitle: "Human-readable overview report", path: "SUMMARY.md", icon: "doc.richtext"),
                        entry(title: "Dump Manifest", subtitle: "Machine-readable schema & counts", path: "manifest.json", icon: "curlybraces")
                    ]
                )
            ]

            if !slug.isEmpty {
                result.append(LCDumpMetadataSectionGroup(
                    id: "macho",
                    title: "Mach-O Structure (\(slug))",
                    entries: [
                        entry(title: "Entitlements (XML)", subtitle: "Code-signed XML entitlements plist", path: "targets/\(slug)/macho/entitlements.plist", icon: "key.fill"),
                        entry(title: "Entitlements (DER)", subtitle: "Decoded ASN.1 DER entitlements", path: "targets/\(slug)/macho/der_entitlements.xml", icon: "key.viewfinder"),
                        entry(title: "Linked Libraries", subtitle: "LC_LOAD_DYLIB & @rpath dependencies", path: "targets/\(slug)/macho/dylibs.json", icon: "link"),
                        entry(title: "Code Signature", subtitle: "SuperBlob, CodeDirectory, flags & CDHash", path: "targets/\(slug)/macho/codesign.json", icon: "checkmark.seal.fill"),
                        entry(title: "Compatibility Doctor", subtitle: "LiveContainer compatibility findings", path: "targets/\(slug)/macho/compatibility.json", icon: "stethoscope"),
                        entry(title: "Segments & Sections", subtitle: "VM layout, protections & section map", path: "targets/\(slug)/macho/segments.json", icon: "square.stack.3d.down.right.fill"),
                        entry(title: "Load Commands", subtitle: "Parsed Mach-O load command table", path: "targets/\(slug)/macho/load_commands.json", icon: "list.number"),
                        entry(title: "Function Starts", subtitle: "LC_FUNCTION_STARTS address & size table", path: "targets/\(slug)/macho/function_starts.jsonl", icon: "function")
                    ]
                ))

                result.append(LCDumpMetadataSectionGroup(
                    id: "strings",
                    title: "Categorized Strings (\(slug))",
                    entries: [
                        entry(title: "URLs & Endpoints", subtitle: "HTTP/HTTPS/WS endpoints extracted from binary", path: "targets/\(slug)/strings/urls.txt", icon: "globe"),
                        entry(title: "URL Schemes", subtitle: "Deep links & custom scheme handlers", path: "targets/\(slug)/strings/schemes.txt", icon: "arrow.triangle.branch"),
                        entry(title: "Filesystem Paths", subtitle: "Embedded paths, bundles & private frameworks", path: "targets/\(slug)/strings/paths.txt", icon: "folder.badge.questionmark"),
                        entry(title: "Identifiers", subtitle: "Reverse-DNS identifiers, domains & keys", path: "targets/\(slug)/strings/identifiers.txt", icon: "tag.fill")
                    ]
                ))
            }

            return result
        }) ?? []

        if !Task.isCancelled {
            groups = scanned
        }
    }
}

private struct LCDumpMetadataRowView: View {
    let title: String
    let subtitle: String
    let relativePath: String
    let systemImage: String
    let exists: Bool
    let sizeBytes: Int64?

    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.body)
                .foregroundStyle(exists ? Color.accentColor : Color.secondary)
                .frame(width: iconWidth)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(exists ? .primary : .secondary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Text(relativePath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            if exists, let sizeBytes {
                Text(LCDumpDisplayHelpers.formatBytes(sizeBytes))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else if !exists {
                Text("Not Present")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Tab 5: Persistent Notes Notebook

struct LCDumpNotesTabView: View {
    let dumpId: String
    @Binding var pendingNoteDraft: LCDumpPendingNoteDraft?
    let onSaved: (String) -> Void

    private let store = LCDumpStore.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedFile: LCDumpNoteFile = .findings
    @State private var savedText = ""
    @State private var draftText = ""
    @State private var isLoading = false
    @State private var isSaving = false
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var pendingSwitchFile: LCDumpNoteFile?

    private var hasUnsavedChanges: Bool {
        !isLoading && loadError == nil && draftText != savedText
    }

    var body: some View {
        VStack(spacing: 0) {
            LCDumpNotesToolbarHeader(
                selectedFile: selectedFile,
                hasUnsavedChanges: hasUnsavedChanges,
                isSaving: isSaving,
                onSelectFile: { nextFile in
                    guard nextFile != selectedFile else { return }
                    if hasUnsavedChanges {
                        pendingSwitchFile = nextFile
                    } else {
                        selectedFile = nextFile
                    }
                },
                onRevert: {
                    draftText = savedText
                    pendingNoteDraft = nil
                },
                onSave: {
                    Task { await saveCurrentNote(showToast: true) }
                }
            )

            if let loadError {
                ContentUnavailableView {
                    Label("Unable to Read Note", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(loadError)
                } actions: {
                    Button("Retry") {
                        Task { await loadSelectedNote() }
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.regular)
                    .buttonBorderShape(.capsule)
                    .fixedSize()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isLoading {
                ProgressView("Loading \(selectedFile.rawValue)…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        GlassEffectContainer(spacing: 6) {
                            HStack(spacing: 6) {
                                LCDumpNoteSnippetChip(title: "# Heading") {
                                    appendSnippet("\n## ")
                                }
                                LCDumpNoteSnippetChip(title: "- Bullet") {
                                    appendSnippet("\n- ")
                                }
                                LCDumpNoteSnippetChip(title: "`Symbol`") {
                                    appendSnippet(" `symbol`")
                                }
                                LCDumpNoteSnippetChip(title: "Timestamp") {
                                    appendSnippet("\n### \(Date().formatted(date: .abbreviated, time: .shortened))\n")
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                    }

                    TextEditor(text: $draftText)
                        .font(.body.monospaced())
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color(.secondarySystemGroupedBackground))
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 12)
                        .accessibilityLabel("Markdown note editor for \(selectedFile.rawValue)")
                }
            }
        }
        .confirmationDialog("Unsaved Changes", item: $pendingSwitchFile, titleVisibility: .visible) { nextFile in
            Button("Save & Switch") {
                Task {
                    if await saveCurrentNote(showToast: true) {
                        selectedFile = nextFile
                    }
                }
            }
            Button("Discard Changes", role: .destructive) {
                draftText = savedText
                pendingNoteDraft = nil
                selectedFile = nextFile
            }
            Button("Cancel", role: .cancel) {}
        } message: { nextFile in
            Text("Save your edits to \(selectedFile.rawValue) before opening \(nextFile.rawValue)?")
        }
        .alert("Save Failed", item: $saveError) { _ in
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .task(id: "\(dumpId)|\(selectedFile.rawValue)") {
            await loadSelectedNote()
        }
        .onChange(of: draftText) { _, _ in
            syncPendingNoteDraft()
        }
        .task(id: "\(dumpId)|\(selectedFile.rawValue)|\(draftText)") {
            guard hasUnsavedChanges else { return }
            do {
                try await Task.sleep(for: .milliseconds(800))
            } catch {
                return
            }
            while isSaving && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled, hasUnsavedChanges else { return }
            await saveCurrentNote(showToast: false)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase != .active {
                flushPendingSaveInBackground()
            }
        }
        .onDisappear {
            flushPendingSaveInBackground()
        }
    }

    private func syncPendingNoteDraft() {
        if hasUnsavedChanges {
            pendingNoteDraft = LCDumpPendingNoteDraft(
                dumpId: dumpId,
                fileName: selectedFile.rawValue,
                content: draftText
            )
        } else if pendingNoteDraft?.dumpId == dumpId && pendingNoteDraft?.fileName == selectedFile.rawValue {
            pendingNoteDraft = nil
        }
    }

    private func flushPendingSaveInBackground() {
        guard hasUnsavedChanges, !isSaving else { return }
        let targetDumpId = dumpId
        let fileName = selectedFile.rawValue
        let contentToSave = draftText
        let storeRef = store
        Task {
            do {
                try await storeRef.saveNote(
                    dumpId: targetDumpId,
                    fileName: fileName,
                    content: contentToSave,
                    append: false
                )
                if dumpId == targetDumpId && selectedFile.rawValue == fileName && draftText == contentToSave {
                    savedText = contentToSave
                    if pendingNoteDraft?.dumpId == targetDumpId && pendingNoteDraft?.fileName == fileName {
                        pendingNoteDraft = nil
                    }
                }
            } catch {
                // Best-effort flush during backgrounding/navigation; draft stays intact if still mounted
            }
        }
    }

    private func loadSelectedNote() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            let content = try await store.readNote(dumpId: dumpId, fileName: selectedFile.rawValue)
            guard !Task.isCancelled else { return }
            savedText = content
            draftText = content
            if pendingNoteDraft?.dumpId == dumpId && pendingNoteDraft?.fileName == selectedFile.rawValue {
                pendingNoteDraft = nil
            }
        } catch {
            guard !Task.isCancelled else { return }
            if case LCDumpStoreError.fileNotFound = error {
                savedText = ""
                draftText = ""
            } else {
                loadError = error.localizedDescription
            }
        }
    }

    @discardableResult
    private func saveCurrentNote(showToast: Bool) async -> Bool {
        let contentToSave = draftText
        let fileName = selectedFile.rawValue
        isSaving = true
        defer { isSaving = false }
        do {
            try await store.saveNote(
                dumpId: dumpId,
                fileName: fileName,
                content: contentToSave,
                append: false
            )
            savedText = contentToSave
            syncPendingNoteDraft()
            if showToast {
                onSaved(fileName)
            }
            return true
        } catch {
            saveError = error.localizedDescription
            return false
        }
    }

    private func appendSnippet(_ snippet: String) {
        if draftText.isEmpty && snippet.hasPrefix("\n") {
            draftText.append(String(snippet.dropFirst()))
        } else {
            draftText.append(snippet)
        }
    }
}

private struct LCDumpNotesToolbarHeader: View {
    let selectedFile: LCDumpNoteFile
    let hasUnsavedChanges: Bool
    let isSaving: Bool
    let onSelectFile: (LCDumpNoteFile) -> Void
    let onRevert: () -> Void
    let onSave: () -> Void

    private var fileSelectionBinding: Binding<LCDumpNoteFile> {
        Binding(
            get: { selectedFile },
            set: { onSelectFile($0) }
        )
    }

    @ViewBuilder
    private var actionButtons: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                if hasUnsavedChanges {
                    Button("Revert", action: onRevert)
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .fixedSize()
                }

                Button(action: onSave) {
                    if isSaving {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Save", systemImage: "square.and.arrow.down")
                            .font(.subheadline.weight(.semibold))
                    }
                }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
                .buttonBorderShape(.capsule)
                .fixedSize()
                .layoutPriority(1)
                .disabled(!hasUnsavedChanges || isSaving)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Picker("Note File", selection: fileSelectionBinding) {
                        ForEach(LCDumpNoteFile.allCases) { file in
                            Text(file.displayName).tag(file)
                        }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize(horizontal: true, vertical: false)

                    Spacer(minLength: 8)

                    actionButtons
                }

                VStack(alignment: .leading, spacing: 8) {
                    Picker("Note File", selection: fileSelectionBinding) {
                        ForEach(LCDumpNoteFile.allCases) { file in
                            Text(file.displayName).tag(file)
                        }
                    }
                    .pickerStyle(.segmented)

                    HStack {
                        Spacer(minLength: 8)
                        actionButtons
                    }
                }
            }

            HStack(spacing: 8) {
                LCDumpBadgePill(
                    isSaving ? "Saving…" : (hasUnsavedChanges ? "Unsaved edits" : "Saved"),
                    systemImage: isSaving ? "arrow.trianglehead.2.clockwise" : (hasUnsavedChanges ? "circle.fill" : "checkmark.circle.fill"),
                    tint: isSaving ? .blue : (hasUnsavedChanges ? .orange : .green)
                )
                Text("Auto-saves & preserved across re-dumps")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 6)
    }
}

private struct LCDumpNoteSnippetChip: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .font(.caption.monospaced())
            .buttonStyle(.glass)
            .controlSize(.small)
            .fixedSize()
    }
}
