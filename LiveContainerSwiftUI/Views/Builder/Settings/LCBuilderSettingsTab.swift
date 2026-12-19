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

    @State private var settings = LCStudioBuildSettings()
    @State private var loadedProjectId: String?
    @State private var newFrameworkInput = ""
    @State private var swiftFlagsText = ""
    @State private var cFlagsText = ""
    @State private var bridgingHeaderText = ""
    @State private var conditionsText = ""
    @State private var linkerFlagsText = ""
    @State private var saveDebounceTask: Task<Void, Never>?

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
        if !settings.minimumIOSVersion.isEmpty && !targets.contains(settings.minimumIOSVersion) {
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

    var body: some View {
        NavigationStack {
            Form {
                if let project = activeProject {
                    targetAndIdentitySection(project: project)
                    sdkAndDeploymentSection
                    compilerAndFlagsSection
                } else {
                    Section("Active Project") {
                        Text("Select or create a project in the Projects tab to configure per-project target and compiler settings.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                LCBuilderToolchainSection(
                    projectId: activeProject?.id,
                    projectName: activeProject?.name ?? "Builder Project",
                    settings: $settings,
                    onPersistSettings: persistImmediately
                )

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
            .onChange(of: settings.sdkVersion) { _, _ in persistImmediately() }
            .onChange(of: settings.minimumIOSVersion) { _, _ in persistImmediately() }
            .onChange(of: settings.swiftLanguageVersion) { _, _ in persistImmediately() }
            .onChange(of: settings.strictConcurrency) { _, _ in persistImmediately() }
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
        }
    }

    // MARK: - Project Settings Sections

    private func targetAndIdentitySection(project: LCStudioProjectInfo) -> some View {
        Section("Target & Identity") {
            LabeledContent("Project", value: project.name)
            HStack {
                Text("Bundle ID")
                Spacer()
                Text(project.bundleIdentifier).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Picker("Target Type", selection: $settings.targetType) {
                ForEach(LCStudioTargetType.allCases) { kind in
                    Label(kind.displayName, systemImage: kind.systemImage).tag(kind)
                }
            }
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
        }
    }

    private var compilerAndFlagsSection: some View {
        Section("Compiler & Linker") {
            Picker("Swift Language", selection: $settings.swiftLanguageVersion) {
                Text("Swift 6").tag("6"); Text("Swift 5").tag("5")
            }
            Picker("Strict Concurrency", selection: $settings.strictConcurrency) {
                Text("Minimal").tag("minimal"); Text("Targeted").tag("targeted"); Text("Complete").tag("complete")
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
        guard let project = activeProject else { loadedProjectId = nil; return }
        let loaded = buildManager.loadSettings(for: project.id)
        settings = loaded
        swiftFlagsText = loaded.swiftFlags.joined(separator: " ")
        cFlagsText = loaded.cFlags.joined(separator: " ")
        bridgingHeaderText = loaded.bridgingHeaderPath ?? ""
        conditionsText = loaded.customCompilationConditions.joined(separator: ", ")
        linkerFlagsText = loaded.extraLinkerFlags.joined(separator: " ")
        loadedProjectId = project.id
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
        final.swiftFlags = Self.splitTokens(swiftFlagsText)
        final.cFlags = Self.splitTokens(cFlagsText)
        let header = bridgingHeaderText.trimmingCharacters(in: .whitespacesAndNewlines)
        final.bridgingHeaderPath = header.isEmpty ? nil : header
        final.customCompilationConditions = conditionsText
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace })
            .map(String.init).filter { !$0.isEmpty }
        final.extraLinkerFlags = Self.splitTokens(linkerFlagsText)
        buildManager.saveSettings(final, for: projectId)
    }

    private static func splitTokens(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).map(String.init).filter { !$0.isEmpty }
    }
}
