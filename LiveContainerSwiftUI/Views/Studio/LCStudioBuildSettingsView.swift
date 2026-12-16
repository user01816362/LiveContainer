//
//  LCStudioBuildSettingsView.swift
//  LiveContainerSwiftUI
//
//  Liquid Glass project build settings form for LiveContainer Studio IDE:
//  target identity, Multi-SDK & deployment target pickers, Swift 6 compiler
//  options, and On-Device / Remote Mac Xcode 27 toolchain configuration.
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
    @State private var copiedCompanionScript = false
    @State private var hasLoaded = false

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
                    isInstalled: sdkManager.resolveSDK(version: settings.sdkVersion) != nil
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
        if !current.isEmpty && !targets.contains(current) {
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
                remoteBuilderToken: $settings.remoteBuilderToken,
                copiedCompanionScript: copiedCompanionScript,
                onCopyCompanionScript: copyCompanionScript
            )
        }
        .navigationTitle("Build Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDoneButton {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        persistSettings()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .onAppear {
            loadInitialSettings()
        }
        .onChange(of: settings.sdkVersion) { _, newVersion in
            guard hasLoaded else { return }
            let valid = sdkManager.validDeploymentTargets(for: newVersion)
            if !valid.isEmpty && !valid.contains(settings.minimumIOSVersion) {
                settings.minimumIOSVersion = valid.first ?? settings.minimumIOSVersion
            }
            persistSettings()
        }
        .onChange(of: settings) { _, _ in
            guard hasLoaded else { return }
            persistSettings()
        }
        .onChange(of: conditionsText) { _, newValue in
            guard hasLoaded else { return }
            let parsed = Self.parseCSVTokens(newValue)
            if settings.customCompilationConditions != parsed {
                settings.customCompilationConditions = parsed
            }
        }
        .onChange(of: linkerFlagsText) { _, newValue in
            guard hasLoaded else { return }
            let parsed = Self.parseLinkerFlags(newValue)
            if settings.extraLinkerFlags != parsed {
                settings.extraLinkerFlags = parsed
            }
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

    private func loadInitialSettings() {
        sdkManager.reloadSDKs()
        buildManager.refreshToolchainAvailability()
        let loaded = buildManager.loadSettings(for: project.id)
        settings = loaded
        conditionsText = loaded.customCompilationConditions.joined(separator: ", ")
        linkerFlagsText = loaded.extraLinkerFlags.joined(separator: " ")
        hasLoaded = true
    }

    private func persistSettings() {
        var finalSettings = settings
        finalSettings.customCompilationConditions = Self.parseCSVTokens(conditionsText)
        finalSettings.extraLinkerFlags = Self.parseLinkerFlags(linkerFlagsText)
        finalSettings.marketingVersion = finalSettings.marketingVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if finalSettings.marketingVersion.isEmpty {
            finalSettings.marketingVersion = "1.0"
        }
        finalSettings.remoteBuilderURL = finalSettings.remoteBuilderURL.trimmingCharacters(in: .whitespacesAndNewlines)
        finalSettings.remoteBuilderToken = finalSettings.remoteBuilderToken.trimmingCharacters(in: .whitespacesAndNewlines)
        buildManager.saveSettings(finalSettings, for: project.id)
        onSettingsSaved?(finalSettings)
    }

    private func copyCompanionScript() {
        UIPasteboard.general.string = buildManager.macCompanionServerScript
        copiedCompanionScript = true
    }

    private static func parseCSVTokens(_ text: String) -> [String] {
        text
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func parseLinkerFlags(_ text: String) -> [String] {
        text
            .split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\t" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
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
            Text("Build as an installable iOS App (.app/.ipa), a LiveContainer Tweak (.dylib), or a Swift Tests bundle.")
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
                    HStack(spacing: 6) {
                        Text(option.displayName)
                        Text(option.isInstalled ? "Installed" : "Not Installed")
                            .foregroundStyle(.secondary)
                    }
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
            Text("Separate `#if` compilation conditions with commas, and extra linker flags with spaces.")
        }
    }
}

// MARK: - Section 4: Toolchain Backend

private struct LCStudioBuildToolchainSection: View {
    @Binding var preferredBackend: LCStudioToolchainBackendKind
    let onDeviceAvailable: Bool
    let availabilityDescription: String
    let onDevicePath: String?
    @Binding var remoteBuilderURL: String
    @Binding var remoteBuilderToken: String
    let copiedCompanionScript: Bool
    let onCopyCompanionScript: () -> Void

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
                VStack(alignment: .leading, spacing: 4) {
                    Text("Remote Mac Builder URL")
                        .font(.subheadline)
                    TextField("http://my-mac.local:8787", text: $remoteBuilderURL)
                        .font(.caption.monospaced())
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Remote Mac Xcode Builder URL")
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Remote Bearer Token")
                        .font(.subheadline)
                    SecureField("Optional bearer token", text: $remoteBuilderToken)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Remote Builder Bearer Token")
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
            Text("Automatic mode uses the on-device Swift/Clang/LLD toolchain when installed and falls back to your Remote Mac Xcode 27 Companion Builder over LAN.")
        }
    }
}
