//
//  LCBuilderSettingsTab.swift
//  LiveContainerSwiftUI
//
//  Grouped Settings tab for LiveContainer Builder: active project identity,
//  SDK/deployment target, Swift/Clang/Linker compiler flags & linked frameworks,
//  plus Toolchain, Performance & Memory, Code Signing, and Module Auto-Assign.
//

import SwiftUI

struct LCBuilderSettingsTab: View {
    @Binding var selectedProjectId: String?
    let onDismissBuilder: () -> Void

    private let sdkManager = LCSDKManager.shared
    private let buildManager = LCStudioBuildManager.shared
    private let linuxManager = LCLinuxWorkspaceManager.shared

    @State private var settings = LCStudioBuildSettings()
    @State private var loadedProjectId: String?
    @State private var newFrameworkInput = ""
    @State private var swiftFlagsText = ""
    @State private var cFlagsText = ""
    @State private var bridgingHeaderText = ""
    @State private var conditionsText = ""
    @State private var linkerFlagsText = ""
    @State private var linuxDevPortText = ""
    @State private var linuxEntryCommandText = ""
    @State private var saveDebounceTask: Task<Void, Never>?
    @State private var deploymentTargetClampedNote: String?

    private var isSwift6LanguageMode: Bool {
        settings.swiftLanguageVersion == "6"
    }

    private var strictConcurrencyBinding: Binding<String> {
        Binding(
            get: { isSwift6LanguageMode ? "complete" : settings.strictConcurrency },
            set: { newValue in
                guard !isSwift6LanguageMode else { return }
                settings.strictConcurrency = newValue
            }
        )
    }

    private var activeProject: LCStudioProjectInfo? {
        if let id = selectedProjectId, let project = LCStudioProjectStore.loadProject(id: id) {
            return project
        }
        return LCStudioProjectStore.listProjects().first
    }

    private var sdkOptions: [(version: String, name: String, installed: Bool)] {
        var seen = Set<String>()
        var items: [(String, String, Bool)] = []
        for sdk in sdkManager.installedSDKs where seen.insert(sdk.version).inserted {
            items.append((sdk.version, sdk.displayName, true))
        }
        for entry in LCSDKCatalogEntry.builtInCatalog where seen.insert(entry.version).inserted {
            items.append((entry.version, entry.displayName, false))
        }
        if !settings.sdkVersion.isEmpty, seen.insert(settings.sdkVersion).inserted {
            items.insert((settings.sdkVersion, "iOS \(settings.sdkVersion) SDK", false), at: 0)
        }
        return items
    }

    private var validDeploymentTargets: [String] {
        var targets = sdkManager.validDeploymentTargets(for: settings.sdkVersion)
        if targets.isEmpty { targets = ["16.0", "17.0", "18.0", "26.0", "27.0"] }
        targets = targets.filter {
            LCSDKManager.compareVersions($0, settings.sdkVersion) != .orderedDescending
        }
        if targets.isEmpty && !settings.sdkVersion.isEmpty {
            targets = [settings.sdkVersion]
        }
        if !settings.minimumIOSVersion.isEmpty
            && LCSDKManager.compareVersions(settings.minimumIOSVersion, settings.sdkVersion) != .orderedDescending
            && !targets.contains(settings.minimumIOSVersion) {
            targets.insert(settings.minimumIOSVersion, at: 0)
        }
        return targets
    }

    private var optimizationBinding: Binding<LCStudioOptimizationLevel> {
        Binding(
            get: { settings.resolvedOptimizationLevel },
            set: { settings.resolvedOptimizationLevel = $0; persistImmediately() }
        )
    }

    private var linuxContainerBinding: Binding<String> {
        Binding(
            get: { settings.linuxContainerId ?? "" },
            set: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                settings.linuxContainerId = trimmed.isEmpty ? nil : trimmed
                persistImmediately()
            }
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                if let project = activeProject {
                    targetAndIdentitySection(project: project)
                    if settings.targetType.isLinuxRuntimeTarget {
                        linuxRuntimeSection
                    } else {
                        sdkAndDeploymentSection
                        compilerAndFlagsSection
                    }
                } else {
                    Section("Active Project") {
                        Text("Select or create a project in the Projects tab to configure per-project target and compiler settings.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                if !settings.targetType.isLinuxRuntimeTarget {
                    LCBuilderToolchainSection(
                        projectId: activeProject?.id,
                        projectName: activeProject?.name ?? "Builder Project",
                        settings: $settings,
                        onPersistSettings: persistImmediately
                    )
                }

                LCBuilderPerformanceAndModuleSection(selectedProjectId: activeProject?.id)
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onDismissBuilder) { Image(systemName: "xmark") }
                        .accessibilityLabel("Close Builder")
                }
            }
            .onAppear { loadSettingsForActiveProject() }
            .onDisappear { flushPendingSave() }
            .onChange(of: selectedProjectId) { _, _ in flushPendingSave(); loadSettingsForActiveProject() }
            .onChange(of: settings.targetType) { _, _ in persistImmediately() }
            .onChange(of: settings.buildNumber) { _, _ in persistImmediately() }
            .onChange(of: settings.sdkVersion) { _, _ in
                clampDeploymentTargetIfNeeded(recordNote: true)
                persistImmediately()
            }
            .onChange(of: settings.minimumIOSVersion) { _, newValue in
                let clamped = clampDeploymentTargetIfNeeded(recordNote: true)
                if !clamped && LCSDKManager.compareVersions(newValue, settings.sdkVersion) != .orderedDescending {
                    deploymentTargetClampedNote = nil
                }
                persistImmediately()
            }
            .onChange(of: settings.swiftLanguageVersion) { _, newVersion in
                if newVersion == "6" && settings.strictConcurrency != "complete" {
                    settings.strictConcurrency = "complete"
                }
                persistImmediately()
            }
            .onChange(of: settings.strictConcurrency) { _, _ in
                if settings.swiftLanguageVersion == "6" && settings.strictConcurrency != "complete" {
                    settings.strictConcurrency = "complete"
                }
                persistImmediately()
            }
            .onChange(of: settings.preferredBackend) { _, _ in persistImmediately() }
            .onChange(of: settings.remoteBuilderAuthMode) { _, _ in persistImmediately() }
            .onChange(of: settings.marketingVersion) { _, _ in scheduleDebouncedSave() }
            .onChange(of: settings.remoteBuilderURL) { _, _ in scheduleDebouncedSave() }
            .onChange(of: settings.remoteBuilderAuthHeaderName) { _, _ in scheduleDebouncedSave() }
            .onChange(of: swiftFlagsText) { _, _ in scheduleDebouncedSave() }
            .onChange(of: cFlagsText) { _, _ in scheduleDebouncedSave() }
            .onChange(of: bridgingHeaderText) { _, _ in scheduleDebouncedSave() }
            .onChange(of: conditionsText) { _, _ in scheduleDebouncedSave() }
            .onChange(of: linkerFlagsText) { _, _ in scheduleDebouncedSave() }
            .onChange(of: linuxDevPortText) { _, _ in scheduleDebouncedSave() }
            .onChange(of: linuxEntryCommandText) { _, _ in scheduleDebouncedSave() }
        }
    }

    // MARK: - Project Settings Sections

    private func targetAndIdentitySection(project: LCStudioProjectInfo) -> some View {
        Section("Target & Identity") {
            LabeledContent("Project", value: project.name)
            if !settings.targetType.isLinuxRuntimeTarget {
                HStack {
                    Text("Bundle ID")
                    Spacer()
                    Text(project.bundleIdentifier).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            Picker("Target Type", selection: $settings.targetType) {
                ForEach(LCStudioTargetType.allCases) { kind in
                    Label(kind.displayName, systemImage: kind.systemImage).tag(kind)
                }
            }
            if !settings.targetType.isLinuxRuntimeTarget {
                HStack {
                    Text("Version")
                    Spacer()
                    TextField("1.0", text: $settings.marketingVersion)
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.numbersAndPunctuation)
                        .frame(maxWidth: 110)
                }
                Stepper(value: $settings.buildNumber, in: 1...99_999) {
                    LabeledContent("Build", value: "\(settings.buildNumber)")
                }
            }
        }
    }

    private var linuxRuntimeSection: some View {
        Section {
            Picker("Preferred OS Container", selection: linuxContainerBinding) {
                Text("Auto (Debian → Ubuntu → Active)").tag("")
                ForEach(linuxManager.containers) { container in
                    Text("\(container.name) (\(container.distro.displayName))")
                        .tag(container.id)
                }
            }

            HStack {
                Text("Dev Port")
                Spacer()
                TextField("Auto", text: $linuxDevPortText)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numberPad)
                    .font(.subheadline.monospacedDigit())
                    .frame(maxWidth: 110)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("Custom Entry Command").font(.subheadline)
                TextField(
                    settings.targetType == .python
                        ? "Auto (e.g. uvicorn main:app --host 0.0.0.0 --port 8000)"
                        : "Auto (e.g. npm run dev)",
                    text: $linuxEntryCommandText
                )
                .font(.caption.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            }
        } header: {
            Text("Linux Runtime")
        } footer: {
            Text("Debian (glibc) is recommended for Python binary wheels and Next.js/Vite native modules. Leave Dev Port and Custom Entry Command empty to auto-detect from project files.")
        }
    }

    private var sdkAndDeploymentSection: some View {
        Section("SDK & Deployment") {
            Picker("iOS SDK", selection: $settings.sdkVersion) {
                ForEach(sdkOptions, id: \.version) { item in
                    Text("\(item.name) (\(item.installed ? "Installed" : "Not Installed"))").tag(item.version)
                }
            }
            Picker("Minimum iOS", selection: $settings.minimumIOSVersion) {
                ForEach(validDeploymentTargets, id: \.self) { target in
                    Text("iOS \(target)").tag(target)
                }
            }
            if let note = deploymentTargetClampedNote {
                Label(note, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var compilerAndFlagsSection: some View {
        Section("Compiler & Linker") {
            Picker("Swift Language", selection: $settings.swiftLanguageVersion) {
                Text("Swift 6").tag("6"); Text("Swift 5").tag("5")
            }
            Picker("Strict Concurrency", selection: strictConcurrencyBinding) {
                Text("Minimal").tag("minimal"); Text("Targeted").tag("targeted"); Text("Complete").tag("complete")
            }
            .disabled(isSwift6LanguageMode)
            if isSwift6LanguageMode {
                Text("Swift 6 language mode enforces Complete strict concurrency checking.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Picker("Optimization", selection: optimizationBinding) {
                ForEach(LCStudioOptimizationLevel.allCases) { level in Text(level.displayName).tag(level) }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Linked Frameworks").font(.subheadline)
                HStack {
                    TextField("Add framework (e.g. Metal)", text: $newFrameworkInput)
                        .font(.caption.monospaced()).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onSubmit { addFramework() }
                    Button("Add", action: addFramework)
                        .font(.caption.weight(.semibold))
                        .disabled(newFrameworkInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                ForEach(settings.linkedFrameworks, id: \.self) { fw in
                    HStack {
                        Label(fw, systemImage: "shippingbox").font(.caption.monospaced())
                        Spacer()
                        Button(role: .destructive) {
                            settings.linkedFrameworks.removeAll { $0 == fw }
                            persistImmediately()
                        } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(fw)")
                    }
                }
            }

            flagField("Swift Flags", placeholder: "-enable-upcoming-feature ExistentialAny", text: $swiftFlagsText)
            flagField("C / ObjC Flags", placeholder: "-fobjc-arc -DENABLE_HOOKS", text: $cFlagsText)
            flagField("Bridging Header", placeholder: "Sources/Bridging-Header.h", text: $bridgingHeaderText)
            flagField("Custom Conditions", placeholder: "DEBUG, LIVECONTAINER_STUDIO", text: $conditionsText)
            flagField("Extra Linker Flags", placeholder: "-ObjC -weak_framework Metal", text: $linkerFlagsText)
        }
    }

    private func flagField(_ title: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.subheadline)
            TextField(placeholder, text: text)
                .font(.caption.monospaced()).textInputAutocapitalization(.never).autocorrectionDisabled()
        }
    }

    // MARK: - Persistence

    private func loadSettingsForActiveProject() {
        sdkManager.reloadSDKs()
        linuxManager.ensureLoaded()
        guard let project = activeProject else { loadedProjectId = nil; return }
        var loaded = buildManager.loadSettings(for: project.id)
        if loaded.swiftLanguageVersion == "6" {
            loaded.strictConcurrency = "complete"
        }
        deploymentTargetClampedNote = nil
        settings = loaded
        let didClamp = clampDeploymentTargetIfNeeded(recordNote: true)
        swiftFlagsText = loaded.swiftFlags.joined(separator: " ")
        cFlagsText = loaded.cFlags.joined(separator: " ")
        bridgingHeaderText = loaded.bridgingHeaderPath ?? ""
        conditionsText = loaded.customCompilationConditions.joined(separator: ", ")
        linkerFlagsText = loaded.extraLinkerFlags.joined(separator: " ")
        linuxDevPortText = loaded.linuxDevPort.map(String.init) ?? ""
        linuxEntryCommandText = loaded.linuxEntryCommand ?? ""
        loadedProjectId = project.id
        if didClamp {
            persistImmediately()
        }
    }

    @discardableResult
    private func clampDeploymentTargetIfNeeded(recordNote: Bool) -> Bool {
        let sdkVer = settings.sdkVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let minVer = settings.minimumIOSVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sdkVer.isEmpty, !minVer.isEmpty else { return false }
        guard LCSDKManager.compareVersions(minVer, sdkVer) == .orderedDescending else {
            return false
        }

        let eligibleTargets = sdkManager
            .validDeploymentTargets(for: sdkVer)
            .filter { LCSDKManager.compareVersions($0, sdkVer) != .orderedDescending }
        let clamped = eligibleTargets.last ?? sdkVer
        guard clamped != settings.minimumIOSVersion else { return false }

        settings.minimumIOSVersion = clamped
        if recordNote {
            deploymentTargetClampedNote = "Adjusted Minimum iOS from \(minVer) to \(clamped) to stay within iOS \(sdkVer) SDK."
        }
        return true
    }

    private func addFramework() {
        let trimmed = newFrameworkInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !settings.linkedFrameworks.contains(trimmed) else { return }
        settings.linkedFrameworks.append(trimmed)
        newFrameworkInput = ""
        persistImmediately()
    }

    private func scheduleDebouncedSave() {
        guard loadedProjectId != nil else { return }
        saveDebounceTask?.cancel()
        saveDebounceTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            persistImmediately()
        }
    }

    private func flushPendingSave() {
        saveDebounceTask?.cancel()
        saveDebounceTask = nil
        persistImmediately()
    }

    private func persistImmediately() {
        guard let projectId = loadedProjectId else { return }
        var final = settings
        if final.swiftLanguageVersion == "6" {
            final.strictConcurrency = "complete"
        }
        if !final.sdkVersion.isEmpty,
           !final.minimumIOSVersion.isEmpty,
           LCSDKManager.compareVersions(final.minimumIOSVersion, final.sdkVersion) == .orderedDescending {
            let eligible = sdkManager
                .validDeploymentTargets(for: final.sdkVersion)
                .filter { LCSDKManager.compareVersions($0, final.sdkVersion) != .orderedDescending }
            final.minimumIOSVersion = eligible.last ?? final.sdkVersion
        }
        final.swiftFlags = Self.splitTokens(swiftFlagsText)
        final.cFlags = Self.splitTokens(cFlagsText)
        let header = bridgingHeaderText.trimmingCharacters(in: .whitespacesAndNewlines)
        final.bridgingHeaderPath = header.isEmpty ? nil : header
        final.customCompilationConditions = conditionsText
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace })
            .map(String.init).filter { !$0.isEmpty }
        final.extraLinkerFlags = Self.splitTokens(linkerFlagsText)
        let trimmedPort = linuxDevPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsedPort = Int(trimmedPort), (1...65535).contains(parsedPort) {
            final.linuxDevPort = parsedPort
        } else if trimmedPort.isEmpty {
            final.linuxDevPort = nil
        }
        let trimmedCmd = linuxEntryCommandText.trimmingCharacters(in: .whitespacesAndNewlines)
        final.linuxEntryCommand = trimmedCmd.isEmpty ? nil : trimmedCmd
        buildManager.saveSettings(final, for: projectId)
    }

    private static func splitTokens(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).map(String.init).filter { !$0.isEmpty }
    }
}
