//
//  LCAppInfoPlistEditorView.swift
//  LiveContainerSwiftUI
//
//  Full structured & Raw XML Info.plist editor for installed apps with search,
//  nested dictionary/array drill-down, presets, validation, backup restore,
//  and optional bundle re-signing.
//

import SwiftUI
import UIKit

enum LCInfoPlistEditorMode: String, CaseIterable, Identifiable {
    case structured = "Structured"
    case rawXML = "Raw XML"

    var id: String { rawValue }
}

struct LCAppInfoPlistEditorView: View {
    @ObservedObject var model: LCAppModel
    @EnvironmentObject private var sharedModel: SharedModel

    @State private var mode: LCInfoPlistEditorMode = .structured
    @State private var entries: [String: LCPlistValue] = [:]
    @State private var xmlText = ""
    @State private var xmlParseError: String?
    @State private var searchQuery = ""
    @State private var hasUnsavedChanges = false
    @State private var didLoadInitial = false

    @State private var resignAfterSave = false
    @State private var isSaving = false
    @State private var showAddKeySheet = false
    @State private var editingScalar: LCPlistEditableScalarKey?
    @State private var showRestoreConfirmation = false

    @State private var alertTitle = ""
    @State private var alertMessage = ""
    @State private var showAlert = false
    @State private var copiedToast = false

    private var isSecondaryLC: Bool {
        sharedModel.multiLCStatus == 2
    }

    private var isAppRunningInMultitask: Bool {
        if model.isAppRunning || sharedModel.activeDebugApp == model {
            return true
        }
        return model.uiContainers.contains { container in
            MultitaskManager.isUsing(container: container.folderName)
                || LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) != nil
        }
    }

    private var isReadOnly: Bool {
        isSecondaryLC || isAppRunningInMultitask
    }

    private var canResign: Bool {
        !model.uiDontSign &&
        !model.uiIs32bit &&
        LCUtils.certificateData() != nil &&
        LCSharedUtils.certificatePassword() != nil
    }

    private var hasOriginalBackup: Bool {
        _ = model.metadataRevision
        return model.appInfo.hasOriginalMetadataBackup()
    }

    private var filteredKeys: [String] {
        let allKeys = entries.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return allKeys }
        return allKeys.filter { key in
            key.localizedCaseInsensitiveContains(q) ||
            (entries[key]?.summaryText.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    var body: some View {
        Group {
            if mode == .structured {
                structuredListView
            } else {
                rawXMLEditorView
            }
        }
        .navigationTitle("Info.plist")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Editor Mode", selection: Binding(
                    get: { mode },
                    set: { switchMode(to: $0) }
                )) {
                    ForEach(LCInfoPlistEditorMode.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                if mode == .structured && !isReadOnly {
                    Button {
                        showAddKeySheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .disabled(isSaving)
                }

                Menu {
                    Button {
                        Task { await savePlist(forceResign: false) }
                    } label: {
                        Label("Save Changes", systemImage: "checkmark.circle")
                    }
                    .disabled(isReadOnly || isSaving || (mode == .rawXML && xmlParseError != nil))

                    if canResign {
                        Button {
                            Task { await savePlist(forceResign: true) }
                        } label: {
                            Label("Save & Re-sign App", systemImage: "signature")
                        }
                        .disabled(isReadOnly || isSaving || (mode == .rawXML && xmlParseError != nil))
                    }

                    if mode == .rawXML {
                        Divider()
                        Button {
                            formatXMLInPlace()
                        } label: {
                            Label("Format XML", systemImage: "text.alignleft")
                        }
                        .disabled(isReadOnly || xmlParseError != nil)
                    }

                    Divider()
                    Button {
                        copyCurrentXML()
                    } label: {
                        Label(copiedToast ? "Copied XML" : "Copy XML", systemImage: copiedToast ? "checkmark" : "doc.on.doc")
                    }

                    if hasOriginalBackup && !isSecondaryLC {
                        Divider()
                        Button(role: .destructive) {
                            showRestoreConfirmation = true
                        } label: {
                            Label("Restore Original Info.plist", systemImage: "arrow.uturn.backward")
                        }
                        .disabled(isSaving || isAppRunningInMultitask)
                    }
                } label: {
                    Image(systemName: hasUnsavedChanges ? "ellipsis.circle.fill" : "ellipsis.circle")
                }
            }
        }
        .searchable(text: $searchQuery, prompt: "Search keys or values")
        .onAppear {
            if !didLoadInitial {
                resignAfterSave = canResign
                loadFromAppInfo()
                didLoadInitial = true
            }
        }
        .onChange(of: model.metadataRevision) { _, _ in
            if !isSaving {
                loadFromAppInfo()
            }
        }
        .task(id: copiedToast) {
            guard copiedToast else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copiedToast = false
        }
        .sheet(isPresented: $showAddKeySheet) {
            LCPlistAddKeySheet(existingKeys: Set(entries.keys), showPresets: true) { newKey, newValue in
                entries[newKey] = newValue
                syncXMLFromEntries()
                hasUnsavedChanges = true
            }
        }
        .sheet(item: $editingScalar) { item in
            LCPlistEntryEditorSheet(
                initialKey: item.key,
                initialValue: item.value,
                allowKeyRename: item.key != "CFBundleExecutable" && item.key != "CFBundleIdentifier",
                existingSiblingKeys: Set(entries.keys.filter { $0 != item.key })
            ) { updatedKey, updatedValue in
                if updatedKey != item.key {
                    entries.removeValue(forKey: item.key)
                }
                entries[updatedKey] = updatedValue
                syncXMLFromEntries()
                hasUnsavedChanges = true
            }
        }
        .confirmationDialog(
            "Restore Original Info.plist?",
            isPresented: $showRestoreConfirmation,
            titleVisibility: .visible
        ) {
            Button(canResign ? "Restore & Re-sign" : "Restore Original", role: .destructive) {
                Task { await restoreOriginal(forceResign: canResign) }
            }
            Button("lc.common.cancel".loc, role: .cancel) {}
        } message: {
            Text("Discards your Info.plist edits and restores the pre-edit snapshot.")
        }
        .alert(alertTitle, isPresented: $showAlert) {
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
    }

    private var structuredListView: some View {
        List {
            if isAppRunningInMultitask && !isSecondaryLC {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.subheadline)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("App Currently Running (Read-Only)")
                                .font(.subheadline.weight(.semibold))
                            Text("Close \(model.displayName) in Multitask or Debug Studio before modifying Info.plist.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                    .listRowBackground(Color.orange.opacity(0.12))
                }
            }

            if model.uiUseLCBundleId {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.subheadline)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("LiveContainer Bundle ID Override Active")
                                .font(.subheadline.weight(.semibold))
                            Text("Use LiveContainer Bundle ID is enabled. LiveContainer overrides CFBundleIdentifier at runtime; edits to CFBundleIdentifier are saved to LCOrignalBundleIdentifier.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                    .listRowBackground(Color.orange.opacity(0.10))
                }
            }

            Section {
                if !isSecondaryLC {
                    Toggle("Re-sign App on Save", isOn: $resignAfterSave)
                        .disabled(!canResign || isSaving || isAppRunningInMultitask)

                    Button {
                        Task { await savePlist(forceResign: resignAfterSave && canResign) }
                    } label: {
                        HStack {
                            if isSaving || model.isSigningInProgress {
                                ProgressView()
                                    .controlSize(.small)
                                Text(model.isSigningInProgress ? "Re-signing App…" : "Saving Info.plist…")
                            } else {
                                Image(systemName: (resignAfterSave && canResign) ? "signature" : "checkmark.circle.fill")
                                Text((resignAfterSave && canResign) ? "Save & Re-sign" : "Save Info.plist")
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(!hasUnsavedChanges || isSaving || isAppRunningInMultitask)
                } else {
                    Label("Secondary LiveContainer cannot edit Info.plist.", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(Color.orange)
                }

                LabeledContent("Top-Level Keys", value: "\(entries.count)")
            }

            Section {
                if filteredKeys.isEmpty {
                    Text(searchQuery.isEmpty ? "Info.plist has no keys." : "No keys match \"\(searchQuery)\".")
                        .foregroundStyle(Color.secondary)
                } else {
                    ForEach(filteredKeys, id: \.self) { key in
                        if let value = entries[key] {
                            rootEntryRow(forKey: key, value: value)
                        }
                    }
                }
            } header: {
                Text("Entries")
            }
        }
        .listStyle(.insetGrouped)
    }

    @ViewBuilder
    private func rootEntryRow(forKey key: String, value: LCPlistValue) -> some View {
        switch value {
        case .dictionary(let childDict):
            NavigationLink {
                LCPlistDictionaryEditorView(
                    title: key,
                    isReadOnly: isReadOnly,
                    dictionary: Binding(
                        get: {
                            if case .dictionary(let latest) = entries[key] {
                                return latest
                            }
                            return childDict
                        },
                        set: { updated in
                            entries[key] = .dictionary(updated)
                            syncXMLFromEntries()
                            hasUnsavedChanges = true
                        }
                    )
                )
            } label: {
                LCPlistKeyValueRowContent(key: key, value: value)
            }
            .swipeActions(edge: .trailing) {
                if !isReadOnly {
                    Button(role: .destructive) {
                        deleteRootKey(key)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }

        case .array(let childArray):
            NavigationLink {
                LCPlistArrayEditorView(
                    title: key,
                    isReadOnly: isReadOnly,
                    array: Binding(
                        get: {
                            if case .array(let latest) = entries[key] {
                                return latest
                            }
                            return childArray
                        },
                        set: { updated in
                            entries[key] = .array(updated)
                            syncXMLFromEntries()
                            hasUnsavedChanges = true
                        }
                    )
                )
            } label: {
                LCPlistKeyValueRowContent(key: key, value: value)
            }
            .swipeActions(edge: .trailing) {
                if !isReadOnly {
                    Button(role: .destructive) {
                        deleteRootKey(key)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }

        case .boolean(let flag):
            HStack(spacing: 10) {
                Button {
                    if !isReadOnly {
                        editingScalar = LCPlistEditableScalarKey(key: key, value: value)
                    }
                } label: {
                    LCPlistKeyValueRowContent(key: key, value: value)
                }
                .buttonStyle(.plain)

                Toggle("", isOn: Binding(
                    get: { flag },
                    set: { newFlag in
                        entries[key] = .boolean(newFlag)
                        syncXMLFromEntries()
                        hasUnsavedChanges = true
                    }
                ))
                .labelsHidden()
                .disabled(isReadOnly)
            }
            .swipeActions(edge: .trailing) {
                if !isReadOnly {
                    Button(role: .destructive) {
                        deleteRootKey(key)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }

        default:
            Button {
                if !isReadOnly {
                    editingScalar = LCPlistEditableScalarKey(key: key, value: value)
                }
            } label: {
                LCPlistKeyValueRowContent(key: key, value: value)
            }
            .buttonStyle(.plain)
            .swipeActions(edge: .trailing) {
                if !isReadOnly {
                    Button(role: .destructive) {
                        deleteRootKey(key)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
    }

    private var rawXMLEditorView: some View {
        VStack(spacing: 0) {
            if isAppRunningInMultitask && !isSecondaryLC {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("App is currently running in Multitask (read-only). Close it before saving changes.")
                        .font(.caption)
                        .foregroundStyle(.primary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.14))
                Divider()
            }

            if model.uiUseLCBundleId {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Use LiveContainer Bundle ID is ON — CFBundleIdentifier is overridden at runtime.")
                        .font(.caption)
                        .foregroundStyle(.primary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.10))
                Divider()
            }

            HStack(spacing: 10) {
                Image(systemName: xmlParseError == nil ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(xmlParseError == nil ? Color.green : Color.red)
                Text(xmlParseError ?? "Valid XML Property List")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(xmlParseError == nil ? Color.secondary : Color.red)
                    .lineLimit(2)
                Spacer()
                if !isSecondaryLC {
                    Button((resignAfterSave && canResign) ? "Save & Re-sign" : "Save") {
                        Task { await savePlist(forceResign: resignAfterSave && canResign) }
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                    .disabled(xmlParseError != nil || !hasUnsavedChanges || isSaving || isAppRunningInMultitask)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)

            Divider()

            TextEditor(text: Binding(
                get: { xmlText },
                set: { newValue in
                    xmlText = newValue
                    hasUnsavedChanges = true
                    validateXML(newValue)
                }
            ))
            .font(.system(size: 12, design: .monospaced))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .disabled(isReadOnly || isSaving)
            .padding(.horizontal, 8)
        }
    }

    private func loadFromAppInfo() {
        let dict = model.appInfo.editableInfoPlistDictionary()
        entries = LCPlistValue.dictionaryFromFoundation(dict)
        xmlText = (try? LCPlistValue.renderXMLString(from: entries)) ?? ""
        xmlParseError = nil
        hasUnsavedChanges = false
    }

    private func syncXMLFromEntries() {
        if let rendered = try? LCPlistValue.renderXMLString(from: entries) {
            xmlText = rendered
            xmlParseError = nil
        }
    }

    private func validateXML(_ text: String) {
        do {
            _ = try LCPlistValue.parseXMLString(text)
            xmlParseError = nil
        } catch {
            xmlParseError = error.localizedDescription
        }
    }

    private func switchMode(to newMode: LCInfoPlistEditorMode) {
        guard newMode != mode else { return }
        if newMode == .rawXML {
            syncXMLFromEntries()
            mode = .rawXML
        } else {
            do {
                let parsed = try LCPlistValue.parseXMLString(xmlText)
                entries = parsed
                xmlParseError = nil
                mode = .structured
            } catch {
                alertTitle = "Invalid XML Plist"
                alertMessage = "Fix the XML syntax error before switching to Structured view:\n\(error.localizedDescription)"
                showAlert = true
            }
        }
    }

    private func formatXMLInPlace() {
        do {
            let parsed = try LCPlistValue.parseXMLString(xmlText)
            entries = parsed
            xmlText = try LCPlistValue.renderXMLString(from: parsed)
            xmlParseError = nil
        } catch {
            xmlParseError = error.localizedDescription
        }
    }

    private func copyCurrentXML() {
        if mode == .structured {
            syncXMLFromEntries()
        }
        UIPasteboard.general.string = xmlText
        copiedToast = true
    }

    private func deleteRootKey(_ key: String) {
        if key == "CFBundleExecutable" || key == "CFBundleIdentifier" {
            alertTitle = "Required Key"
            alertMessage = "\"\(key)\" is required by iOS and LiveContainer to launch the app and cannot be deleted."
            showAlert = true
            return
        }
        entries.removeValue(forKey: key)
        syncXMLFromEntries()
        hasUnsavedChanges = true
    }

    private func savePlist(forceResign: Bool) async {
        isSaving = true
        defer { isSaving = false }
        do {
            let dictToSave: [String: LCPlistValue]
            if mode == .rawXML {
                dictToSave = try LCPlistValue.parseXMLString(xmlText)
                entries = dictToSave
                xmlParseError = nil
            } else {
                dictToSave = entries
            }

            let foundationDict = LCPlistValue.foundationDictionary(from: dictToSave)
            try await model.replaceInfoPlist(foundationDict, resignAfterSave: forceResign)
            hasUnsavedChanges = false
            loadFromAppInfo()

            alertTitle = "lc.common.success".loc
            alertMessage = forceResign
                ? "Info.plist saved and app bundle re-signed."
                : "Info.plist saved."
            showAlert = true
        } catch {
            alertTitle = "lc.common.error".loc
            alertMessage = error.localizedDescription
            showAlert = true
        }
    }

    private func restoreOriginal(forceResign: Bool) async {
        isSaving = true
        defer { isSaving = false }
        do {
            try await model.resetMetadataToOriginal(resignAfterSave: forceResign)
            hasUnsavedChanges = false
            loadFromAppInfo()
            alertTitle = "lc.common.success".loc
            alertMessage = forceResign
                ? "Original Info.plist restored and bundle re-signed."
                : "Original Info.plist restored."
            showAlert = true
        } catch {
            alertTitle = "lc.common.error".loc
            alertMessage = error.localizedDescription
            showAlert = true
        }
    }
}
