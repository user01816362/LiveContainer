//
//  LCLinuxSystemsTab.swift
//  LiveContainerSwiftUI
//
//  Linux Systems management & Optional OS Catalog tab:
//  - Installed OS cards (Start / Stop / Restart, Export `.tar.gz`, Configure
//    RAM/CPU/Shell/Host Mounts/Port Forwarding, Delete with confirmation).
//  - Optional OS Catalog ("Download OS") featuring all `LCLinuxDistroID`
//    options with prominent Recommended badges on Alpine & Debian, 1-tap
//    Software Preset picker, Custom OCI image pull sheet, `.tar.gz`/`.tar.xz`
//    archive importer, and live download/provisioning progress.
//

import SwiftUI
import SwiptermKit
import UniformTypeIdentifiers

private struct LCLinuxExportArchiveItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct LCLinuxSystemsTab: View {
    let onOpenTerminal: () -> Void
    let onDismissHub: () -> Void

    private let linuxManager = LCLinuxWorkspaceManager.shared

    @State private var selectedPreset: LCLinuxSoftwarePreset = .devGitHub
    @State private var installingDistro: LCLinuxDistroID?
    @State private var configuringContainer: LCLinuxContainerRecord?
    @State private var pendingDeleteContainer: LCLinuxContainerRecord?
    @State private var showCustomOCISheet = false
    @State private var showImportArchivePicker = false
    @State private var pendingImportArchiveURL: URL?
    @State private var importArchiveName = ""
    @State private var exportItem: LCLinuxExportArchiveItem?
    @State private var statusToast: String?

    private var catalogDistros: [LCLinuxDistroID] {
        LCLinuxDistroID.allCases.filter { $0 != .customOCI && $0 != .customArchive }
    }

    private var allowedArchiveTypes: [UTType] {
        var types: [UTType] = [.gzip, .archive, .data]
        if let xz = UTType(filenameExtension: "xz") {
            types.append(xz)
        }
        if let tar = UTType(filenameExtension: "tar") {
            types.append(tar)
        }
        return types
    }

    private var isRuntimeBusy: Bool {
        if linuxManager.isOperating { return true }
        switch linuxManager.runtimeState {
        case .booting, .stopping, .provisioning:
            return true
        case .stopped, .running, .failed:
            return false
        }
    }

    private var liveProgressInfo: (message: String, progress: Double)? {
        if case .provisioning(let msg, let prog) = linuxManager.runtimeState {
            return (msg, prog)
        }
        if case .booting(let msg) = linuxManager.runtimeState {
            return (msg, 0)
        }
        if case .stopping = linuxManager.runtimeState {
            return ("Stopping Linux OS…", 0)
        }
        if linuxManager.isOperating {
            return (linuxManager.statusMessage ?? "Working…", linuxManager.operationProgress)
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            List {
                if let info = liveProgressInfo {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                ProgressView()
                                    .controlSize(.small)
                                Text(info.message.isEmpty ? "Working…" : info.message)
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                if info.progress > 0 {
                                    Text("\(Int(min(max(info.progress, 0), 1) * 100))%")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if info.progress > 0 {
                                ProgressView(value: min(max(info.progress, 0), 1))
                                    .progressViewStyle(.linear)
                            }
                        }
                        .padding(.vertical, 4)
                    } header: {
                        Text("Active Operation")
                    }
                }

                installedSystemsSection
                downloadCatalogSection
                customSourcesSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Systems")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onDismissHub) {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Close Linux Workspace")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Pull Custom OCI Image…", systemImage: "shippingbox") {
                            showCustomOCISheet = true
                        }
                        Button("Import .tar.gz / .tar.xz…", systemImage: "square.and.arrow.down") {
                            showImportArchivePicker = true
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .disabled(isRuntimeBusy)
                    .accessibilityLabel("Add Linux System")
                }
            }
            .lcToast(message: $statusToast, duration: .seconds(2.4))
            .sheet(item: $installingDistro) { distro in
                LCLinuxInstallDistroSheet(
                    distro: distro,
                    initialPreset: selectedPreset
                ) { name, ociRef, preset, memoryMB, cpuCount in
                    installOS(
                        name: name,
                        distro: distro,
                        ociReference: ociRef,
                        preset: preset,
                        memoryMB: memoryMB,
                        cpuCount: cpuCount
                    )
                }
            }
            .sheet(isPresented: $showCustomOCISheet) {
                LCLinuxInstallDistroSheet(
                    distro: .customOCI,
                    initialPreset: selectedPreset
                ) { name, ociRef, preset, memoryMB, cpuCount in
                    installOS(
                        name: name,
                        distro: .customOCI,
                        ociReference: ociRef,
                        preset: preset,
                        memoryMB: memoryMB,
                        cpuCount: cpuCount
                    )
                }
            }
            .sheet(item: $configuringContainer) { container in
                LCLinuxContainerConfigSheet(container: container)
            }
            .sheet(item: $exportItem) { item in
                ActivityViewController(activityItems: [item.url])
                    .presentationDetents([.medium, .large])
            }
            .fileImporter(
                isPresented: $showImportArchivePicker,
                allowedContentTypes: allowedArchiveTypes
            ) { result in
                switch result {
                case .success(let url):
                    importArchiveName = url.deletingPathExtension().deletingPathExtension().lastPathComponent
                    pendingImportArchiveURL = url
                case .failure(let error):
                    LCLinuxAlertPresenter.shared.report(error, title: "Linux Systems")
                }
            }
            .alert("Import Linux Archive", item: $pendingImportArchiveURL) { url in
                TextField("System Name", text: $importArchiveName)
                Button("Import") {
                    let chosenName = importArchiveName.trimmingCharacters(in: .whitespacesAndNewlines)
                    importArchive(from: url, name: chosenName.isEmpty ? "Imported Linux" : chosenName)
                }
                Button("Cancel", role: .cancel) {}
            } message: { url in
                Text("Import \"\(url.lastPathComponent)\" as a new Linux OS container.")
            }
            .alert("Delete Linux OS?", item: $pendingDeleteContainer) { container in
                Button("Delete \"\(container.name)\"", role: .destructive) {
                    deleteContainer(container)
                }
                Button("Cancel", role: .cancel) {}
            } message: { container in
                Text("This permanently removes \"\(container.name)\" and its guest root filesystem (\(ByteCountFormatter.string(fromByteCount: container.diskBytes, countStyle: .file))).")
            }
            .modifier(LCLinuxProgressOverlay(manager: linuxManager))
        }
    }

    // MARK: - Installed Systems Section

    private var installedSystemsSection: some View {
        Section {
            if linuxManager.containers.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No Linux Systems Installed")
                        .font(.subheadline.weight(.semibold))
                    Text("Linux systems are completely optional and downloaded on demand. Choose Alpine or Debian below to get started.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else {
                ForEach(linuxManager.containers) { container in
                    installedContainerCard(container)
                }
            }
        } header: {
            Text("Installed Systems")
        }
    }

    private func installedContainerCard(_ container: LCLinuxContainerRecord) -> some View {
        let isThisRunning = (linuxManager.activeContainerId == container.id && linuxManager.isRunning)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: container.distro.systemImage)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(isThisRunning ? Color.green : Color.accentColor)
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(container.name)
                            .font(.headline)
                            .lineLimit(1)
                        LCStatusPill(
                            text: isThisRunning ? "Running" : "Stopped",
                            tint: isThisRunning ? .green : .secondary
                        )
                    }

                    Text("\(container.distro.displayName) · \(container.softwarePreset.displayName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text("\(container.memoryLimitMB) MB RAM · \(container.cpuCount) vCPU · \(ByteCountFormatter.string(fromByteCount: container.diskBytes, countStyle: .file))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Spacer()
            }

            HStack(spacing: 8) {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        if isThisRunning {
                            Button {
                                onOpenTerminal()
                            } label: {
                                Label("Terminal", systemImage: "terminal")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button {
                                restartContainer()
                            } label: {
                                Label("Restart", systemImage: "arrow.clockwise")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isRuntimeBusy)

                            Button(role: .destructive) {
                                guard !isRuntimeBusy else { return }
                                Task { await linuxManager.stopOS() }
                            } label: {
                                Label("Stop", systemImage: "stop.fill")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isRuntimeBusy)
                        } else {
                            Button {
                                startContainer(container)
                            } label: {
                                Label("Start", systemImage: "play.fill")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(isRuntimeBusy)
                        }
                    }
                    .padding(.vertical, 1)
                }
                .scrollIndicators(.hidden)

                Menu {
                    Button("Configure…", systemImage: "slider.horizontal.3") {
                        configuringContainer = container
                    }
                    Button("Export .tar.gz", systemImage: "square.and.arrow.up") {
                        exportContainer(container)
                    }
                    .disabled(isRuntimeBusy)
                    Divider()
                    Button("Delete OS", systemImage: "trash", role: .destructive) {
                        pendingDeleteContainer = container
                    }
                    .disabled(isRuntimeBusy)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .disabled(isRuntimeBusy)
                .accessibilityLabel("Options for \(container.name)")
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Optional OS Catalog ("Download OS")

    private var downloadCatalogSection: some View {
        Section {
            Picker("Software Preset", selection: $selectedPreset) {
                ForEach(LCLinuxSoftwarePreset.allCases) { preset in
                    Text(preset.shortDisplayName).tag(preset)
                }
            }
            .pickerStyle(.segmented)
            .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))

            VStack(alignment: .leading, spacing: 2) {
                Text(selectedPreset.displayName)
                    .font(.subheadline.weight(.semibold))
                Text(selectedPreset.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(catalogDistros) { distro in
                catalogRow(distro)
            }
        } header: {
            Text("Download OS")
        } footer: {
            Text("All Linux images are optional and stored cleanly inside Application Support. Alpine is fastest & lightest; Debian provides full glibc compatibility.")
        }
    }

    private func catalogRow(_ distro: LCLinuxDistroID) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: distro.systemImage)
                .font(.title3)
                .foregroundStyle(distro.isRecommended ? Color.accentColor : Color.secondary)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 4) {
                Text(distro.displayName)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)

                if let badge = distro.recommendedBadge, !badge.isEmpty {
                    let tint: Color = distro == .alpine ? .green : .blue
                    let parts = badge.components(separatedBy: " · ")
                    if parts.count >= 2 {
                        HStack(spacing: 6) {
                            LCStatusPill(text: parts[0], tint: tint)
                            Text(parts.dropFirst().joined(separator: " · "))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(tint)
                                .lineLimit(1)
                        }
                    } else {
                        LCStatusPill(text: badge, tint: tint)
                    }
                }

                Text(distro.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                Text("~\(distro.approximateDownloadMB) MB · \(distro.packageManagerName) · default: \(distro.defaultOCIReference)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button {
                installingDistro = distro
            } label: {
                Text("Get")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isRuntimeBusy)
        }
        .padding(.vertical, 3)
    }

    // MARK: - Custom OCI & Archive Import Section

    private var customSourcesSection: some View {
        Section("Custom Images & Archives") {
            Button {
                showCustomOCISheet = true
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Pull Custom OCI Image")
                            .foregroundStyle(.primary)
                        Text("Pull any arm64 OCI tag like ubuntu:24.04 or ghcr.io/owner/image")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: LCLinuxDistroID.customOCI.systemImage)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .disabled(isRuntimeBusy)

            Button {
                showImportArchivePicker = true
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Import .tar.gz / .tar.xz Archive")
                            .foregroundStyle(.primary)
                        Text("Import a local rootfs tarball or previously exported Linux backup")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: LCLinuxDistroID.customArchive.systemImage)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .disabled(isRuntimeBusy)
        }
    }

    // MARK: - Actions

    private func startContainer(_ container: LCLinuxContainerRecord) {
        guard !isRuntimeBusy else { return }
        Task {
            do {
                try await linuxManager.startOS(containerId: container.id)
                if linuxManager.sessions.isEmpty {
                    let session = try await linuxManager.createSession()
                    linuxManager.activeSessionId = session.id
                }
                onOpenTerminal()
            } catch {
                LCLinuxAlertPresenter.shared.report(error, title: "Linux Systems")
            }
        }
    }

    private func restartContainer() {
        guard !isRuntimeBusy else { return }
        Task {
            do {
                try await linuxManager.restartOS()
                statusToast = "Restarted Linux OS"
            } catch {
                LCLinuxAlertPresenter.shared.report(error, title: "Linux Systems")
            }
        }
    }

    private func installOS(
        name: String,
        distro: LCLinuxDistroID,
        ociReference: String?,
        preset: LCLinuxSoftwarePreset,
        memoryMB: Int,
        cpuCount: Int
    ) {
        guard !isRuntimeBusy else { return }
        Task {
            do {
                let record = try await linuxManager.createAndInstallOS(
                    name: name,
                    distro: distro,
                    ociReference: ociReference,
                    softwarePreset: preset,
                    memoryLimitMB: memoryMB,
                    cpuCount: cpuCount
                )
                linuxManager.selectedContainerId = record.id
                statusToast = "Installed \(record.name)"
            } catch {
                LCLinuxAlertPresenter.shared.report(error, title: "Linux Systems")
            }
        }
    }

    private func importArchive(from url: URL, name: String) {
        guard !isRuntimeBusy else { return }
        Task {
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let record = try await linuxManager.importOSArchive(
                    from: url,
                    name: name,
                    distro: .customArchive
                )
                linuxManager.selectedContainerId = record.id
                statusToast = "Imported \(record.name)"
            } catch {
                LCLinuxAlertPresenter.shared.report(error, title: "Linux Systems")
            }
        }
    }

    private func exportContainer(_ container: LCLinuxContainerRecord) {
        guard !isRuntimeBusy else { return }
        Task {
            do {
                let archiveURL = try await linuxManager.exportOSArchive(containerId: container.id)
                exportItem = LCLinuxExportArchiveItem(url: archiveURL)
            } catch {
                LCLinuxAlertPresenter.shared.report(error, title: "Linux Systems")
            }
        }
    }

    private func deleteContainer(_ container: LCLinuxContainerRecord) {
        guard !isRuntimeBusy else { return }
        Task {
            do {
                try await linuxManager.deleteOS(containerId: container.id)
                statusToast = "Deleted \(container.name)"
            } catch {
                LCLinuxAlertPresenter.shared.report(error, title: "Linux Systems")
            }
        }
    }
}

// MARK: - Install Distro / Custom OCI Sheet

private struct LCLinuxInstallDistroSheet: View {
    @Environment(\.dismiss) private var dismiss

    let distro: LCLinuxDistroID
    let onInstall: (String, String?, LCLinuxSoftwarePreset, Int, Int) -> Void

    @State private var name: String
    @State private var ociReference: String
    @State private var preset: LCLinuxSoftwarePreset
    @State private var memoryLimitMB: Int = 1024
    @State private var cpuCount: Int = 2
    @State private var availableTags: [LCLinuxImageTag] = []
    @State private var isLoadingTags = false
    @State private var tagSearch = ""
    @State private var manualTag = ""
    @State private var tagLoadError: String?
    @State private var showAllTags = false
    @State private var didEditName = false

    private var supportsVersionPicker: Bool {
        LCLinuxRegistryCatalog.dockerHubRepository(for: distro) != nil
    }

    private var familyName: String {
        switch distro {
        case .ubuntu: "Ubuntu"
        case .debian: "Debian"
        case .alpine: "Alpine"
        case .arch: "Arch"
        case .fedora: "Fedora"
        case .kali: "Kali"
        case .nixos: "NixOS"
        default: distro.displayName
        }
    }

    init(
        distro: LCLinuxDistroID,
        initialPreset: LCLinuxSoftwarePreset,
        onInstall: @escaping (String, String?, LCLinuxSoftwarePreset, Int, Int) -> Void
    ) {
        self.distro = distro
        self.onInstall = onInstall
        _name = State(initialValue: distro == .customOCI ? "Custom Linux" : distro.displayName)
        _ociReference = State(initialValue: distro.defaultOCIReference)
        _preset = State(initialValue: initialPreset)
    }

    private var canInstall: Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return false }
        if distro == .customOCI {
            return !ociReference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return true
    }

    private func loadTags() async {
        guard supportsVersionPicker else { return }
        isLoadingTags = true
        tagLoadError = nil
        do {
            let fetched = try await LCLinuxRegistryCatalog.fetchTags(for: distro, search: tagSearch)
            isLoadingTags = false
            tagLoadError = fetched.isEmpty && !tagSearch.isEmpty
                ? "No matching arm64 tags found for '\(tagSearch)'."
                : nil
            availableTags = fetched
        } catch {
            isLoadingTags = false
            tagLoadError = error.localizedDescription
            availableTags = []
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("System Identity") {
                    TextField("Display Name", text: $name)
                        .onChange(of: name) { _, _ in didEditName = true }
                    if distro == .customOCI {
                        TextField("OCI Image (e.g. ubuntu:26.04)", text: $ociReference)
                            .font(.system(.body, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        LabeledContent("Image", value: ociReference)
                        LabeledContent("Approx. Size", value: "~\(distro.approximateDownloadMB) MB")
                    }
                }

                if supportsVersionPicker {
                    Section {
                        HStack(spacing: 8) {
                            TextField("Search version (e.g. 26)", text: $tagSearch)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .onSubmit { Task { await loadTags() } }
                            Button {
                                Task { await loadTags() }
                            } label: {
                                if isLoadingTags {
                                    ProgressView()
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                }
                            }
                            .buttonStyle(.borderless)
                            .disabled(isLoadingTags)
                        }

                        let visibleTags = showAllTags ? availableTags : Array(availableTags.prefix(12))
                        ForEach(visibleTags) { tag in
                            let ref = LCLinuxRegistryCatalog.reference(distro: distro, tag: tag.name)
                            Button {
                                ociReference = ref
                                if !didEditName {
                                    name = "\(familyName) \(tag.name)"
                                }
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(tag.name)
                                            .font(.body.weight(.semibold))
                                        if !tag.displaySubtitle.isEmpty {
                                            Text(tag.displaySubtitle)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if ociReference == ref {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }

                        if availableTags.count > 12 {
                            Button(showAllTags ? "Show Fewer Versions" : "Show All \(availableTags.count) Versions") {
                                showAllTags.toggle()
                            }
                            .font(.caption)
                        }

                        if let tagLoadError {
                            Text(tagLoadError)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    } header: {
                        Text("Available Versions (arm64)")
                    } footer: {
                        Text("Versions are fetched from the public image registry. You can also enter a tag manually below if a server is unreachable.")
                    }

                    Section("Manual Tag Override") {
                        TextField("Tag (e.g. 26.04 or 26.10)", text: $manualTag)
                            .font(.system(.body, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        HStack {
                            Button("Apply Tag") {
                                let clean = manualTag.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !clean.isEmpty else { return }
                                ociReference = LCLinuxRegistryCatalog.reference(distro: distro, tag: clean)
                                if !didEditName {
                                    name = "\(familyName) \(clean)"
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(manualTag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            Spacer()
                        }
                    }
                }

                Section {
                    Picker("Preset", selection: $preset) {
                        ForEach(LCLinuxSoftwarePreset.allCases) { item in
                            Text(item.displayName).tag(item)
                        }
                    }
                    .pickerStyle(.inline)
                } header: {
                    Text("Software Preset")
                } footer: {
                    Text(preset.subtitle)
                }

                Section("Resources") {
                    Stepper("Memory: \(memoryLimitMB) MB", value: $memoryLimitMB, in: 256...4096, step: 256)
                    Stepper("CPU Cores: \(cpuCount)", value: $cpuCount, in: 1...8)
                }
            }
            .navigationTitle(distro == .customOCI ? "Pull OCI Image" : "Install \(distro.displayName)")
            .navigationBarTitleDisplayMode(.inline)
            .task { await loadTags() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Install") {
                        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let cleanRef = ociReference.trimmingCharacters(in: .whitespacesAndNewlines)
                        onInstall(
                            cleanName,
                            cleanRef.isEmpty ? nil : cleanRef,
                            preset,
                            memoryLimitMB,
                            cpuCount
                        )
                        dismiss()
                    }
                    .disabled(!canInstall)
                }
            }
        }
    }
}

// MARK: - Container Configuration Sheet (RAM / CPU / Shell / Mounts / Ports)

private struct LCLinuxContainerConfigSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let linuxManager = LCLinuxWorkspaceManager.shared

    @State private var draft: LCLinuxContainerRecord
    @State private var newPortText = ""
    @State private var newPortProtocol: ContainerPort.TransportProtocol = .tcp
    @State private var togglingMountIDs: Set<String> = []
    @State private var pendingReservedPort: UInt16?

    init(container: LCLinuxContainerRecord) {
        _draft = State(initialValue: container)
    }

    private var isCurrentlyRunning: Bool {
        linuxManager.activeContainerId == draft.id && linuxManager.isRunning
    }

    private var parsedForwardPort: UInt16? {
        let trimmed = newPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), (1...65535).contains(value) else {
            return nil
        }
        return UInt16(value)
    }

    var body: some View {
        NavigationStack {
            Form {
                if isCurrentlyRunning {
                    Section {
                        Label(
                            "This Linux system is currently running. Changes to VM specs (RAM, vCPU, default shell, and mounts) take effect after restarting the VM.",
                            systemImage: "arrow.clockwise.circle"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }
                }

                Section("General") {
                    TextField("Name", text: $draft.name)
                    TextField("Default Shell", text: $draft.defaultShell)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    Stepper("Memory: \(draft.memoryLimitMB) MB", value: $draft.memoryLimitMB, in: 256...4096, step: 256)
                    Stepper("CPU Cores: \(draft.cpuCount)", value: $draft.cpuCount, in: 1...8)
                } header: {
                    Text("Resources")
                } footer: {
                    if isCurrentlyRunning {
                        Text("This VM is currently running. RAM and vCPU changes take effect after restarting the VM.")
                    }
                }

                Section {
                    if draft.hostMounts.isEmpty {
                        Text("No host mounts configured.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach($draft.hostMounts) { $mount in
                            let mountID = mount.id
                            Toggle(isOn: Binding(
                                get: { mount.enabled },
                                set: { enabled in
                                    let previousValue = mount.enabled
                                    guard previousValue != enabled, !togglingMountIDs.contains(mountID) else { return }
                                    mount.enabled = enabled
                                    togglingMountIDs.insert(mountID)
                                    Task {
                                        defer { togglingMountIDs.remove(mountID) }
                                        do {
                                            try await linuxManager.toggleMount(
                                                containerId: draft.id,
                                                mountId: mountID,
                                                enabled: enabled
                                            )
                                        } catch {
                                            if let idx = draft.hostMounts.firstIndex(where: { $0.id == mountID }) {
                                                draft.hostMounts[idx].enabled = previousValue
                                            }
                                            LCLinuxAlertPresenter.shared.report(error, title: "Linux Systems")
                                        }
                                    }
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(mount.label)
                                            .font(.subheadline.weight(.medium))
                                            .lineLimit(1)
                                        LCStatusPill(
                                            text: mount.readOnly ? "RO" : "RW",
                                            tint: .secondary,
                                            horizontalPadding: 5,
                                            verticalPadding: 1.5
                                        )
                                    }
                                    Text(mount.guestPath)
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .disabled(togglingMountIDs.contains(mountID))
                        }
                    }
                } header: {
                    Text("Host Mounts")
                }

                Section {
                    HStack(spacing: 8) {
                        TextField("Port (e.g. 8080)", text: $newPortText)
                            .keyboardType(.numberPad)
                            .font(.system(.body, design: .monospaced))
                        Picker("Protocol", selection: $newPortProtocol) {
                            Text("TCP").tag(ContainerPort.TransportProtocol.tcp)
                            Text("UDP").tag(ContainerPort.TransportProtocol.udp)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 110)

                        Button {
                            addPortForward()
                        } label: {
                            Text("Forward")
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(parsedForwardPort == nil)
                    }

                    if !linuxManager.forwardedPorts.isEmpty {
                        ForEach(linuxManager.forwardedPorts, id: \.self) { port in
                            HStack {
                                Text("\(port.transportProtocol.rawValue.uppercased()) :\(port.number)")
                                    .font(.system(.subheadline, design: .monospaced))
                                Spacer()
                                Button(role: .destructive) {
                                    removePortForward(port)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }

                    if let status = linuxManager.networkStatus, !status.ports.isEmpty {
                        ForEach(status.ports) { portInfo in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(portInfo.id.transportProtocol.rawValue.uppercased()) :\(portInfo.id.number)")
                                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                                    if let proc = portInfo.processes.first?.name {
                                        Text(proc)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { portInfo.isForwarded },
                                    set: { enabled in
                                        do {
                                            try linuxManager.setPortForwarding(
                                                port: portInfo.id.number,
                                                proto: portInfo.id.transportProtocol,
                                                enabled: enabled
                                            )
                                        } catch {
                                            LCLinuxAlertPresenter.shared.report(error, title: "Linux Systems")
                                        }
                                    }
                                ))
                                .labelsHidden()
                            }
                        }
                    }
                } header: {
                    Text("Port Forwarding")
                } footer: {
                    Text("Forwarded TCP/UDP ports are reachable on localhost from iOS apps and Safari while this Linux OS is running.")
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle("Configure \(draft.name)")
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog("Forward reserved port \(pendingReservedPort.map(String.init) ?? "")?", isPresented: Binding(
                get: { pendingReservedPort != nil },
                set: { if !$0 { pendingReservedPort = nil } }
            )) {
                if let port = pendingReservedPort {
                    Button("Forward Port \(port)") {
                        pendingReservedPort = nil
                        commitPortForward(port)
                    }
                }
                Button("Cancel", role: .cancel) { pendingReservedPort = nil }
            } message: {
                Text("This port is used by iOS system services or local pairing tunnels. Forwarding it may break those services.")
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do {
                            try linuxManager.updateContainerConfig(draft)
                            dismiss()
                        } catch {
                            LCLinuxAlertPresenter.shared.report(error, title: "Linux Systems")
                        }
                    }
                }
            }
        }
    }

    private func addPortForward() {
        guard let portNum = parsedForwardPort else { return }
        // Well-known iOS services share loopback ports; confirm before binding one.
        if portNum < 1024 || [51820, 62078, 49152].contains(portNum) {
            pendingReservedPort = portNum
            return
        }
        commitPortForward(portNum)
    }

    private func commitPortForward(_ portNum: UInt16) {
        do {
            try linuxManager.setPortForwarding(port: portNum, proto: newPortProtocol, enabled: true)
            newPortText = ""
        } catch {
            LCLinuxAlertPresenter.shared.report(error, title: "Linux Systems")
        }
    }

    private func removePortForward(_ port: ContainerPort) {
        do {
            try linuxManager.setPortForwarding(port: port.number, proto: port.transportProtocol, enabled: false)
        } catch {
            LCLinuxAlertPresenter.shared.report(error, title: "Linux Systems")
        }
    }
}
