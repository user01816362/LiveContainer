//
//  LCStudioBuildSettingsView.swift
//  LiveContainerSwiftUI
//
//  Liquid Glass project build settings form for LiveContainer Studio IDE:
//  target identity, Multi-SDK & deployment target pickers, Swift 6 compiler
//  options, and On-Device / Remote Mac Xcode 27 toolchain configuration with
//  optional Keychain-backed authentication and inline connection testing.
//

import SwiftUI
import UIKit

struct LCStudioBuildSettingsView: View {
    @Environment(\.dismiss) private var dismiss

    let project: LCStudioProjectInfo
    var showsDoneButton: Bool = true
    var onSettingsSaved: ((LCStudioBuildSettings) -> Void)? = nil

    private let sdkManager = LCSDKManager.shared
    private let buildManager = LCStudioBuildManager.shared

    @State private var settings = LCStudioBuildSettings()
    @State private var conditionsText = ""
    @State private var linkerFlagsText = ""
    @State private var remoteTokenInput = ""
    @State private var revealRemoteToken = false
    @State private var hasStoredRemoteToken = false
    @State private var maskedRemoteTokenPreview: String?
    @State private var showClearRemoteTokenConfirmation = false
    @State private var isTestingRemoteBuilder = false
    @State private var remoteTestBanner: RemoteBuilderTestBanner?
    @State private var copiedCompanionScript = false
    @State private var hasLoaded = false
    @State private var saveDebounceTask: Task<Void, Never>?
    @State private var remoteTestTask: Task<Void, Never>?
    @State private var remoteTestGeneration = 0
    @State private var didFlushOnDone = false
    @State private var lastPersistedSettings: LCStudioBuildSettings?

    private struct RemoteBuilderTestBanner: Equatable {
        let isSuccess: Bool
        let message: String
        let xcodeVersion: String?
        let availableSDKs: [String]
        let latencyMs: Int?
    }

    private var availableSDKChoices: [LCStudioSDKPickerOption] {
        var seen = Set<String>()
        var options: [LCStudioSDKPickerOption] = []

        for installed in sdkManager.installedSDKs {
            if seen.insert(installed.version).inserted {
                options.append(
                    LCStudioSDKPickerOption(
                        version: installed.version,
                        displayName: installed.displayName,
                        isInstalled: true
                    )
                )
            }
        }

        for entry in LCSDKCatalogEntry.builtInCatalog {
            if seen.insert(entry.version).inserted {
                options.append(
                    LCStudioSDKPickerOption(
                        version: entry.version,
                        displayName: entry.displayName,
                        isInstalled: false
                    )
                )
            }
        }

        if !settings.sdkVersion.isEmpty && seen.insert(settings.sdkVersion).inserted {
            options.insert(
                LCStudioSDKPickerOption(
                    version: settings.sdkVersion,
                    displayName: "iOS \(settings.sdkVersion) SDK",
                    isInstalled: sdkManager.installedSDKs.contains { $0.version == settings.sdkVersion }
                ),
                at: 0
            )
        }

        return options
    }

    private var validDeploymentTargets: [String] {
        var targets = sdkManager.validDeploymentTargets(for: settings.sdkVersion)
        if targets.isEmpty {
            targets = ["16.0", "17.0", "18.0", "26.0", "27.0"]
        }
        let current = settings.minimumIOSVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let sdkTrimmed = settings.sdkVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty,
           !targets.contains(current),
           (sdkTrimmed.isEmpty || LCSDKManager.compareVersions(current, sdkTrimmed) != .orderedDescending) {
            targets.insert(current, at: 0)
        }
        return targets
    }

    private var isSelectedSDKInstalled: Bool {
        sdkManager.installedSDKs.contains { $0.version == settings.sdkVersion }
    }

    var body: some View {
        let formContent = Form {
            LCStudioBuildTargetSection(
                projectName: project.name,
                bundleIdentifier: project.bundleIdentifier,
                targetType: $settings.targetType,
                marketingVersion: $settings.marketingVersion,
                buildNumber: $settings.buildNumber
            )

            LCStudioBuildSDKSection(
                sdkVersion: $settings.sdkVersion,
                minimumIOSVersion: $settings.minimumIOSVersion,
                sdkOptions: availableSDKChoices,
                validDeploymentTargets: validDeploymentTargets,
                isSelectedSDKInstalled: isSelectedSDKInstalled,
                installedSDKCount: sdkManager.installedSDKs.count
            )

            LCStudioBuildCompilerSection(
                swiftLanguageVersion: $settings.swiftLanguageVersion,
                strictConcurrency: $settings.strictConcurrency,
                optimizationLevel: $settings.optimizationLevel,
                conditionsText: $conditionsText,
                linkerFlagsText: $linkerFlagsText
            )

            LCStudioBuildToolchainSection(
                preferredBackend: $settings.preferredBackend,
                onDeviceAvailable: buildManager.toolchainAvailability.onDeviceFrameworkPresent,
                availabilityDescription: buildManager.toolchainAvailability.description,
                onDevicePath: buildManager.toolchainAvailability.onDevicePath,
                remoteBuilderURL: $settings.remoteBuilderURL,
                remoteBuilderAuthMode: $settings.remoteBuilderAuthMode,
                remoteBuilderAuthHeaderName: $settings.remoteBuilderAuthHeaderName,
                remoteTokenInput: $remoteTokenInput,
                revealRemoteToken: $revealRemoteToken,
                hasStoredRemoteToken: hasStoredRemoteToken,
                maskedRemoteTokenPreview: maskedRemoteTokenPreview,
                isTestingRemoteBuilder: isTestingRemoteBuilder,
                testBannerSuccess: remoteTestBanner?.isSuccess,
                testBannerMessage: remoteTestBanner?.message,
                testBannerXcodeVersion: remoteTestBanner?.xcodeVersion,
                testBannerSDKs: remoteTestBanner?.availableSDKs ?? [],
                testBannerLatencyMs: remoteTestBanner?.latencyMs,
                copiedCompanionScript: copiedCompanionScript,
                onSaveRemoteToken: saveRemoteToken,
                onRequestClearRemoteToken: { showClearRemoteTokenConfirmation = true },
                onTestRemoteBuilder: {
                    startRemoteBuilderTest()
                },
                onCopyCompanionScript: copyCompanionScript
            )
        }
        .navigationTitle("Build Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDoneButton {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        flushPendingSave(commitTypedToken: true)
                        didFlushOnDone = true
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .confirmationDialog(
            "Clear Remote Builder Token?",
            isPresented: $showClearRemoteTokenConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear Token", role: .destructive) {
                clearRemoteToken()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the saved remote Mac builder token for \(project.name) from the iOS Keychain.")
        }
        .onAppear {
            loadInitialSettings()
        }
        .onDisappear {
            cancelRemoteTest(clearBanner: false)
            if !didFlushOnDone {
                flushPendingSave(commitTypedToken: true)
            }
        }
        // Immediate persistence for discrete picker & stepper controls
        .onChange(of: settings.sdkVersion) { _, newVersion in
            guard hasLoaded else { return }
            let clamped = clampedMinimumIOSVersion(settings.minimumIOSVersion, forSDK: newVersion)
            if settings.minimumIOSVersion != clamped {
                settings.minimumIOSVersion = clamped
            }
            persistSettings(commitTypedToken: false)
        }
        .onChange(of: settings.minimumIOSVersion) { _, _ in
            guard hasLoaded else { return }
            persistSettings(commitTypedToken: false)
        }
        .onChange(of: settings.targetType) { _, _ in
            guard hasLoaded else { return }
            persistSettings(commitTypedToken: false)
        }
        .onChange(of: settings.buildNumber) { _, _ in
            guard hasLoaded else { return }
            persistSettings(commitTypedToken: false)
        }
        .onChange(of: settings.swiftLanguageVersion) { _, _ in
            guard hasLoaded else { return }
            persistSettings(commitTypedToken: false)
        }
        .onChange(of: settings.strictConcurrency) { _, _ in
            guard hasLoaded else { return }
            persistSettings(commitTypedToken: false)
        }
        .onChange(of: settings.optimizationLevel) { _, _ in
            guard hasLoaded else { return }
            persistSettings(commitTypedToken: false)
        }
        .onChange(of: settings.preferredBackend) { _, _ in
            guard hasLoaded else { return }
            persistSettings(commitTypedToken: false)
        }
        .onChange(of: settings.remoteBuilderAuthMode) { _, _ in
            guard hasLoaded else { return }
            cancelRemoteTest(clearBanner: true)
            persistSettings(commitTypedToken: false)
        }
        // Debounced persistence for free-form text inputs
        .onChange(of: settings.marketingVersion) { _, _ in
            scheduleDebouncedPersist()
        }
        .onChange(of: settings.remoteBuilderURL) { _, newValue in
            let stripped = newValue
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
            if stripped != newValue {
                settings.remoteBuilderURL = stripped
                return
            }
            guard hasLoaded else { return }
            cancelRemoteTest(clearBanner: true)
            scheduleDebouncedPersist()
        }
        .onChange(of: settings.remoteBuilderAuthHeaderName) { _, _ in
            guard hasLoaded else { return }
            cancelRemoteTest(clearBanner: true)
            scheduleDebouncedPersist()
        }
        .onChange(of: remoteTokenInput) { _, _ in
            guard hasLoaded else { return }
            if isTestingRemoteBuilder {
                cancelRemoteTest(clearBanner: true)
            }
        }
        .onChange(of: conditionsText) { _, newValue in
            guard hasLoaded else { return }
            let parsed = Self.parseCompilationConditions(newValue)
            if settings.customCompilationConditions != parsed {
                settings.customCompilationConditions = parsed
            }
            scheduleDebouncedPersist()
        }
        .onChange(of: linkerFlagsText) { _, newValue in
            guard hasLoaded else { return }
            let parsed = Self.parseLinkerFlags(newValue)
            if settings.extraLinkerFlags != parsed {
                settings.extraLinkerFlags = parsed
            }
            scheduleDebouncedPersist()
        }
        .task(id: copiedCompanionScript) {
            guard copiedCompanionScript else { return }
            try? await Task.sleep(for: .seconds(2.2))
            copiedCompanionScript = false
        }

        if showsDoneButton {
            NavigationStack {
                formContent
            }
        } else {
            formContent
        }
    }

    // MARK: - Persistence & Remote Token Helpers

    private func loadInitialSettings() {
        didFlushOnDone = false
        sdkManager.reloadSDKs()
        buildManager.refreshToolchainAvailability()
        var loaded = buildManager.loadSettings(for: project.id)
        // Never hold plaintext remote builder token inside settings JSON state
        loaded.remoteBuilderToken = ""
        loaded.minimumIOSVersion = clampedMinimumIOSVersion(loaded.minimumIOSVersion, forSDK: loaded.sdkVersion)
        settings = loaded
        lastPersistedSettings = loaded
        conditionsText = loaded.customCompilationConditions.joined(separator: ", ")
        linkerFlagsText = loaded.extraLinkerFlags.map { flag in
            if flag.contains(where: { $0.isWhitespace }) {
                return "\"\(flag.replacingOccurrences(of: "\"", with: "\\\""))\""
            }
            return flag
        }.joined(separator: " ")
        refreshRemoteTokenIndicators()
        hasLoaded = true
    }

    private func clampedMinimumIOSVersion(_ candidate: String, forSDK sdkVersion: String) -> String {
        let valid = sdkManager.validDeploymentTargets(for: sdkVersion)
        guard !valid.isEmpty else { return candidate }
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if valid.contains(trimmed) {
            return trimmed
        }
        guard let first = valid.first, let last = valid.last else {
            return trimmed.isEmpty ? "17.0" : trimmed
        }
        if trimmed.isEmpty {
            return first
        }
        if LCSDKManager.compareVersions(trimmed, last) == .orderedDescending {
            return last
        }
        if LCSDKManager.compareVersions(trimmed, first) == .orderedAscending {
            return first
        }
        return valid.last(where: { LCSDKManager.compareVersions($0, trimmed) != .orderedDescending }) ?? first
    }

    private func refreshRemoteTokenIndicators() {
        hasStoredRemoteToken = LCAgentKeychain.hasRemoteBuilderToken(for: project.id)
        maskedRemoteTokenPreview = LCAgentKeychain.maskedRemoteBuilderTokenPreview(for: project.id)
    }

    private func scheduleDebouncedPersist() {
        guard hasLoaded else { return }
        saveDebounceTask?.cancel()
        saveDebounceTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            persistSettings(commitTypedToken: false)
        }
    }

    private func flushPendingSave(commitTypedToken: Bool) {
        saveDebounceTask?.cancel()
        saveDebounceTask = nil
        guard hasLoaded else { return }
        persistSettings(commitTypedToken: commitTypedToken)
    }

    private func normalizedSettings() -> LCStudioBuildSettings {
        var finalSettings = settings
        finalSettings.minimumIOSVersion = clampedMinimumIOSVersion(
            finalSettings.minimumIOSVersion,
            forSDK: finalSettings.sdkVersion
        )
        finalSettings.customCompilationConditions = Self.parseCompilationConditions(conditionsText)
        finalSettings.extraLinkerFlags = Self.parseLinkerFlags(linkerFlagsText)
        finalSettings.marketingVersion = finalSettings.marketingVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if finalSettings.marketingVersion.isEmpty {
            finalSettings.marketingVersion = "1.0"
        }
        finalSettings.remoteBuilderURL = finalSettings.remoteBuilderURL
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        finalSettings.remoteBuilderAuthHeaderName = LCAgentKeychain.sanitizeHeaderName(finalSettings.remoteBuilderAuthHeaderName)
        finalSettings.remoteBuilderToken = ""
        return finalSettings
    }

    private func persistSettings(commitTypedToken: Bool) {
        let finalSettings = normalizedSettings()
        var tokenToPersist: String? = nil
        if commitTypedToken && finalSettings.remoteBuilderAuthMode != .none {
            let sanitized = LCAgentKeychain.sanitizeSecret(remoteTokenInput)
            if !sanitized.isEmpty {
                tokenToPersist = sanitized
                remoteTokenInput = ""
                revealRemoteToken = false
            }
        }
        if finalSettings == lastPersistedSettings && tokenToPersist == nil {
            return
        }
        buildManager.saveSettings(finalSettings, for: project.id, remoteToken: tokenToPersist)
        lastPersistedSettings = finalSettings
        if tokenToPersist != nil {
            refreshRemoteTokenIndicators()
        }
        onSettingsSaved?(finalSettings)
    }

    private func saveRemoteToken() {
        let sanitized = LCAgentKeychain.sanitizeSecret(remoteTokenInput)
        guard !sanitized.isEmpty else { return }
        cancelRemoteTest(clearBanner: false)
        let finalSettings = normalizedSettings()
        buildManager.saveSettings(finalSettings, for: project.id, remoteToken: sanitized)
        lastPersistedSettings = finalSettings
        remoteTokenInput = ""
        revealRemoteToken = false
        refreshRemoteTokenIndicators()
        onSettingsSaved?(finalSettings)
        remoteTestBanner = RemoteBuilderTestBanner(
            isSuccess: true,
            message: "Saved remote builder token securely in Keychain.",
            xcodeVersion: nil,
            availableSDKs: [],
            latencyMs: nil
        )
    }

    private func clearRemoteToken() {
        cancelRemoteTest(clearBanner: true)
        LCAgentKeychain.deleteRemoteBuilderToken(for: project.id)
        remoteTokenInput = ""
        revealRemoteToken = false
        refreshRemoteTokenIndicators()
        let finalSettings = normalizedSettings()
        buildManager.saveSettings(finalSettings, for: project.id, remoteToken: nil)
        lastPersistedSettings = finalSettings
        onSettingsSaved?(finalSettings)
    }

    private func cancelRemoteTest(clearBanner: Bool) {
        remoteTestGeneration += 1
        remoteTestTask?.cancel()
        remoteTestTask = nil
        isTestingRemoteBuilder = false
        if clearBanner {
            remoteTestBanner = nil
        }
    }

    private func startRemoteBuilderTest() {
        cancelRemoteTest(clearBanner: true)
        let generation = remoteTestGeneration
        remoteTestTask = Task {
            await testRemoteBuilder(generation: generation)
        }
    }

    private func testRemoteBuilder(generation: Int) async {
        let finalSettings = normalizedSettings()
        let sanitizedInput = LCAgentKeychain.sanitizeSecret(remoteTokenInput)
        let tokenOverride: String? = (finalSettings.remoteBuilderAuthMode != .none && !sanitizedInput.isEmpty)
            ? sanitizedInput
            : nil

        isTestingRemoteBuilder = true
        remoteTestBanner = nil
        defer {
            if generation == remoteTestGeneration {
                isTestingRemoteBuilder = false
                remoteTestTask = nil
            }
        }

        do {
            let result = try await buildManager.testRemoteBuilderConnection(
                settings: finalSettings,
                projectId: project.id,
                tokenOverride: tokenOverride
            )

            guard !Task.isCancelled, generation == remoteTestGeneration else { return }

            if result.ok {
                // Auto-save newly entered token to Keychain & persist settings on success
                buildManager.saveSettings(finalSettings, for: project.id, remoteToken: tokenOverride)
                lastPersistedSettings = finalSettings
                if tokenOverride != nil {
                    remoteTokenInput = ""
                    revealRemoteToken = false
                    refreshRemoteTokenIndicators()
                }
                onSettingsSaved?(finalSettings)
            }

            let cleanedMessage = result.message.trimmingCharacters(in: .whitespacesAndNewlines)
            remoteTestBanner = RemoteBuilderTestBanner(
                isSuccess: result.ok,
                message: cleanedMessage.isEmpty
                    ? (result.ok ? "Connected to Remote Mac Builder." : "Remote Mac Builder reported an error.")
                    : cleanedMessage,
                xcodeVersion: result.xcodeVersion,
                availableSDKs: result.availableSDKs,
                latencyMs: result.latencyMs
            )
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == remoteTestGeneration else { return }
            remoteTestBanner = RemoteBuilderTestBanner(
                isSuccess: false,
                message: error.localizedDescription,
                xcodeVersion: nil,
                availableSDKs: [],
                latencyMs: nil
            )
        }
    }

    private func copyCompanionScript() {
        UIPasteboard.general.string = buildManager.macCompanionServerScript
        copiedCompanionScript = true
    }

    private static func parseCompilationConditions(_ text: String) -> [String] {
        var results: [String] = []
        var seen = Set<String>()
        let rawTokens = text.split(whereSeparator: {
            $0 == "," || $0 == ";" || $0.isWhitespace || $0.isNewline
        })
        var idx = 0
        while idx < rawTokens.count {
            var token = String(rawTokens[idx]).trimmingCharacters(in: .whitespacesAndNewlines)
            idx += 1
            if token == "-D" {
                if idx < rawTokens.count {
                    token = String(rawTokens[idx]).trimmingCharacters(in: .whitespacesAndNewlines)
                    idx += 1
                } else {
                    continue
                }
            } else if token.hasPrefix("-D") && token.count > 2 {
                token = String(token.dropFirst(2))
            }
            guard !token.isEmpty, seen.insert(token).inserted else { continue }
            results.append(token)
        }
        return results
    }

    private static func parseLinkerFlags(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var activeQuote: Character? = nil
        var isEscaping = false

        for ch in text {
            if isEscaping {
                current.append(ch)
                isEscaping = false
                continue
            }
            if ch == "\\" && activeQuote != "'" {
                isEscaping = true
                continue
            }
            if let quote = activeQuote {
                if ch == quote {
                    activeQuote = nil
                } else {
                    current.append(ch)
                }
                continue
            }
            if ch == "\"" || ch == "'" {
                activeQuote = ch
                continue
            }
            if ch.isWhitespace || ch.isNewline {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if isEscaping {
            current.append("\\")
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }
}

// MARK: - Picker Option Value Type

private struct LCStudioSDKPickerOption: Identifiable, Hashable {
    var id: String { version }
    let version: String
    let displayName: String
    let isInstalled: Bool
}

// MARK: - Section 1: Target & Identity

private struct LCStudioBuildTargetSection: View {
    let projectName: String
    let bundleIdentifier: String
    @Binding var targetType: LCStudioTargetType
    @Binding var marketingVersion: String
    @Binding var buildNumber: Int

    var body: some View {
        Section {
            HStack {
                Text("Project")
                Spacer()
                Text(projectName)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack {
                Text("Bundle ID")
                Spacer()
                Text(bundleIdentifier)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Picker("Target Type", selection: $targetType) {
                ForEach(LCStudioTargetType.allCases) { kind in
                    Label(kind.displayName, systemImage: kind.systemImage)
                        .tag(kind)
                }
            }
            .accessibilityLabel("Target Type")

            HStack {
                Text("Marketing Version")
                Spacer()
                TextField("1.0", text: $marketingVersion)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .frame(maxWidth: 120)
                    .accessibilityLabel("Marketing Version")
            }

            Stepper(value: $buildNumber, in: 1...99_999) {
                HStack {
                    Text("Build Number")
                    Spacer()
                    Text("\(buildNumber)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityLabel("Build Number \(buildNumber)")
        } header: {
            Text("Target & Identity")
        } footer: {
            Text("Build as an installable iOS App (.app/.ipa), a LiveContainer Module (.dylib), or a Swift Tests bundle.")
        }
    }
}

// MARK: - Section 2: iOS SDK & Deployment Target

private struct LCStudioBuildSDKSection: View {
    @Binding var sdkVersion: String
    @Binding var minimumIOSVersion: String
    let sdkOptions: [LCStudioSDKPickerOption]
    let validDeploymentTargets: [String]
    let isSelectedSDKInstalled: Bool
    let installedSDKCount: Int

    var body: some View {
        Section {
            Picker("iOS SDK", selection: $sdkVersion) {
                ForEach(sdkOptions) { option in
                    Text("\(option.displayName) (\(option.isInstalled ? "Installed" : "Not Installed"))")
                        .tag(option.version)
                }
            }
            .accessibilityLabel("iOS SDK Version")

            HStack(spacing: 8) {
                Image(systemName: isSelectedSDKInstalled ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(isSelectedSDKInstalled ? Color.green : Color.orange)
                    .accessibilityHidden(true)
                Text(
                    isSelectedSDKInstalled
                        ? "iOS \(sdkVersion) SDK is installed locally for on-device builds."
                        : "iOS \(sdkVersion) SDK is not installed on-device. Import it in SDK Manager or build via Remote Mac Xcode."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)

            Picker("Minimum iOS", selection: $minimumIOSVersion) {
                ForEach(validDeploymentTargets, id: \.self) { target in
                    Text("iOS \(target)")
                        .tag(target)
                }
            }
            .accessibilityLabel("Minimum iOS Deployment Target")

            NavigationLink {
                LCSDKManagerView(showsDoneButton: false)
            } label: {
                HStack {
                    Label("Manage iOS SDKs…", systemImage: "cpu")
                    Spacer()
                    LCAgentBadgePill(
                        installedSDKCount == 1 ? "1 installed" : "\(installedSDKCount) installed",
                        tint: installedSDKCount > 0 ? .blue : .orange
                    )
                }
            }
            .accessibilityHint("Opens the Multi-SDK Manager to import, inspect, or remove iOS SDKs.")
        } header: {
            Text("iOS SDK & Deployment")
        } footer: {
            Text("Deployment target options adapt automatically to the selected SDK's valid target range.")
        }
    }
}

// MARK: - Section 3: Compiler Options

private struct LCStudioBuildCompilerSection: View {
    @Binding var swiftLanguageVersion: String
    @Binding var strictConcurrency: String
    @Binding var optimizationLevel: String
    @Binding var conditionsText: String
    @Binding var linkerFlagsText: String

    var body: some View {
        Section {
            Picker("Swift Language", selection: $swiftLanguageVersion) {
                Text("Swift 6").tag("6")
                Text("Swift 5").tag("5")
            }
            .accessibilityLabel("Swift Language Version")

            Picker("Strict Concurrency", selection: $strictConcurrency) {
                Text("Minimal").tag("minimal")
                Text("Targeted").tag("targeted")
                Text("Complete").tag("complete")
            }
            .accessibilityLabel("Strict Concurrency Checking")

            Picker("Optimization", selection: $optimizationLevel) {
                Text("Debug (-Onone)").tag("debug")
                Text("Release (-O)").tag("release")
            }
            .accessibilityLabel("Optimization Level")

            VStack(alignment: .leading, spacing: 4) {
                Text("Custom Compilation Conditions")
                    .font(.subheadline)
                TextField("DEBUG, LIVECONTAINER_STUDIO", text: $conditionsText)
                    .font(.caption.monospaced())
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .accessibilityLabel("Custom #if Compilation Conditions")
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Extra Linker Flags")
                    .font(.subheadline)
                TextField("-ObjC -framework Metal", text: $linkerFlagsText)
                    .font(.caption.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityLabel("Extra Linker Flags")
            }
        } header: {
            Text("Compiler Options")
        } footer: {
            Text("Separate `#if` compilation conditions with commas or spaces (optional `-D` prefix stripped), and extra linker flags with spaces.")
        }
    }
}

// MARK: - Section 4: Toolchain Backend & Remote Mac Builder

private struct LCStudioBuildToolchainSection: View {
    @Binding var preferredBackend: LCStudioToolchainBackendKind
    let onDeviceAvailable: Bool
    let availabilityDescription: String
    let onDevicePath: String?
    @Binding var remoteBuilderURL: String
    @Binding var remoteBuilderAuthMode: LCAgentAuthMode
    @Binding var remoteBuilderAuthHeaderName: String
    @Binding var remoteTokenInput: String
    @Binding var revealRemoteToken: Bool
    let hasStoredRemoteToken: Bool
    let maskedRemoteTokenPreview: String?
    let isTestingRemoteBuilder: Bool
    let testBannerSuccess: Bool?
    let testBannerMessage: String?
    let testBannerXcodeVersion: String?
    let testBannerSDKs: [String]
    let testBannerLatencyMs: Int?
    let copiedCompanionScript: Bool
    let onSaveRemoteToken: () -> Void
    let onRequestClearRemoteToken: () -> Void
    let onTestRemoteBuilder: () -> Void
    let onCopyCompanionScript: () -> Void

    private var trimmedRemoteURL: String {
        remoteBuilderURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var remoteURLValidationMessage: String? {
        guard !trimmedRemoteURL.isEmpty else { return nil }
        return LCAgentEndpointValidator.validationMessage(for: trimmedRemoteURL)
    }

    private var sanitizedRemoteToken: String {
        LCAgentKeychain.sanitizeSecret(remoteTokenInput)
    }

    private var customHeaderValidationMessage: String? {
        guard remoteBuilderAuthMode == .customHeader else { return nil }
        let trimmed = remoteBuilderAuthHeaderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let checked = LCAgentKeychain.sanitizeHeaderName(trimmed, fallback: " ")
        if checked == " " {
            return "Invalid or forbidden HTTP header name — requests will fall back to X-API-Key."
        }
        return nil
    }

    var body: some View {
        Section {
            Picker("Toolchain Backend", selection: $preferredBackend) {
                ForEach(LCStudioToolchainBackendKind.allCases) { backend in
                    Label(backend.displayName, systemImage: backend.systemImage)
                        .tag(backend)
                }
            }
            .accessibilityLabel("Preferred Toolchain Backend")

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: onDeviceAvailable ? "checkmark.circle.fill" : "info.circle.fill")
                        .foregroundStyle(onDeviceAvailable ? Color.green : Color.orange)
                        .accessibilityHidden(true)
                    Text(onDeviceAvailable ? "On-Device Toolchain Ready" : "On-Device Toolchain Not Installed")
                        .font(.subheadline.weight(.semibold))
                }

                Text(availabilityDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let onDevicePath, !onDevicePath.isEmpty {
                    Text(onDevicePath)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
            .padding(.vertical, 2)

            if preferredBackend == .auto || preferredBackend == .remoteBuilder {
                // 1. Remote Mac Builder URL + live inline validation
                VStack(alignment: .leading, spacing: 4) {
                    Text("Remote Mac Builder URL")
                        .font(.subheadline)
                    TextField("http://my-mac.local:8787", text: $remoteBuilderURL)
                        .font(.caption.monospaced())
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .accessibilityLabel("Remote Mac Xcode Builder URL")
                }

                if let remoteURLValidationMessage {
                    Label(remoteURLValidationMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                // 2. Authentication mode directly below Remote Builder URL
                Picker("Authentication", selection: $remoteBuilderAuthMode) {
                    ForEach(LCAgentAuthMode.remoteBuilderCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .accessibilityLabel("Remote Builder Authentication Mode")

                switch remoteBuilderAuthMode {
                case .none:
                    Label(
                        "No authentication header will be sent. Start your Mac companion server without LC_BUILDER_TOKEN.",
                        systemImage: "lock.open"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)

                case .customHeader:
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Header Name")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("X-API-Key", text: $remoteBuilderAuthHeaderName)
                            .font(.subheadline.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .accessibilityLabel("Remote Builder Custom Auth Header Name")
                    }

                    if let customHeaderValidationMessage {
                        Label(customHeaderValidationMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    remoteTokenRows

                case .bearer, .xAPIKey, .oauthPKCE, .awsSigV4:
                    remoteTokenRows
                }

                // 3. Inline Test Remote Builder button directly below token input
                Button(action: onTestRemoteBuilder) {
                    HStack(spacing: 8) {
                        if isTestingRemoteBuilder {
                            ProgressView()
                                .controlSize(.small)
                            Text("Testing Remote Builder…")
                        } else {
                            Label("Test Remote Builder", systemImage: "bolt.horizontal.circle.fill")
                                .fontWeight(.semibold)
                        }
                    }
                    .frame(minHeight: 36)
                }
                .disabled(isTestingRemoteBuilder || trimmedRemoteURL.isEmpty || remoteURLValidationMessage != nil)

                if let testBannerMessage, let testBannerSuccess {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: testBannerSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(testBannerSuccess ? Color.green : Color.red)
                                .padding(.top, 1)
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 4) {
                                Text(testBannerMessage)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(testBannerSuccess ? Color.primary : Color.red)
                                    .fixedSize(horizontal: false, vertical: true)

                                HStack(spacing: 6) {
                                    if let xcodeVersion = LCAgentDisplayHelpers.nonEmpty(testBannerXcodeVersion) {
                                        let formattedXcode = xcodeVersion.lowercased().hasPrefix("xcode")
                                            ? xcodeVersion
                                            : "Xcode \(xcodeVersion)"
                                        LCAgentBadgePill(formattedXcode, systemImage: "hammer.fill", tint: .blue)
                                    }
                                    if let latencyMs = testBannerLatencyMs {
                                        LCAgentBadgePill("\(latencyMs) ms", systemImage: "speedometer", tint: testBannerSuccess ? .green : .secondary)
                                    }
                                }

                                if !testBannerSDKs.isEmpty {
                                    Text("SDKs: \(testBannerSDKs.joined(separator: ", "))")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(.vertical, 4)
                    .textSelection(.enabled)
                }

                Button(action: onCopyCompanionScript) {
                    HStack(spacing: 8) {
                        Image(systemName: copiedCompanionScript ? "checkmark.circle.fill" : "doc.on.doc")
                            .foregroundStyle(copiedCompanionScript ? AnyShapeStyle(.green) : AnyShapeStyle(.tint))
                            .accessibilityHidden(true)
                        Text(copiedCompanionScript ? "Copied Mac Companion Script" : "Copy Mac Xcode 27 Companion Script")
                            .fontWeight(.medium)
                    }
                }
                .accessibilityHint("Copies the Python Mac Xcode 27 companion builder server script to your clipboard.")
            }
        } header: {
            Text("Toolchain Backend")
        } footer: {
            Text("Automatic mode uses the on-device Swift/Clang/LLD toolchain when installed and falls back to your Remote Mac Xcode 27 Companion Builder over LAN. Remote builder tokens are stored securely in the iOS Keychain.")
        }
    }

    @ViewBuilder
    private var remoteTokenRows: some View {
        if hasStoredRemoteToken {
            HStack {
                Text("Saved Token")
                Spacer()
                LCAgentBadgePill(
                    maskedRemoteTokenPreview ?? "Stored in Keychain",
                    systemImage: "lock.fill",
                    tint: .green
                )
            }
        }

        HStack(spacing: 6) {
            Group {
                if revealRemoteToken {
                    TextField(
                        hasStoredRemoteToken ? "Enter new token to replace…" : "Token (Optional)",
                        text: $remoteTokenInput
                    )
                } else {
                    SecureField(
                        hasStoredRemoteToken ? "Enter new token to replace…" : "Token (Optional)",
                        text: $remoteTokenInput
                    )
                }
            }
            .font(.subheadline.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.done)
            .onSubmit(onSaveRemoteToken)
            .accessibilityLabel("Remote Builder Token")

            Button {
                revealRemoteToken.toggle()
            } label: {
                Image(systemName: revealRemoteToken ? "eye.slash" : "eye")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(revealRemoteToken ? "Hide remote builder token" : "Show remote builder token")
        }

        if !sanitizedRemoteToken.isEmpty {
            Button(action: onSaveRemoteToken) {
                Label("Save Token to Keychain", systemImage: "key.fill")
                    .fontWeight(.medium)
            }
        }

        if hasStoredRemoteToken {
            Button(role: .destructive, action: onRequestClearRemoteToken) {
                Label("Clear Saved Token", systemImage: "trash")
            }
        }
    }
}
