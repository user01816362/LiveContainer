//
//  LCMultiLCManagementView.swift
//  LiveContainer
//
//  Created by s s on 2025/9/1.
//

import SwiftUI

private let multiLCLaunchPriorityKey = "LCMultiLaunchPriority"

private struct LaunchPriorityLC: Identifiable, Hashable, Sendable {
    let scheme: String
    let displayName: String

    var id: String { scheme }
}

private let secondaryLiveContainerNames = [
    "LiveContainer2",
    "LiveContainer3"
]

private let knownLiveContainers = [
    LaunchPriorityLC(scheme: "livecontainer", displayName: "LiveContainer"),
    LaunchPriorityLC(scheme: "livecontainer2", displayName: "LiveContainer2"),
    LaunchPriorityLC(scheme: "livecontainer3", displayName: "LiveContainer3")
]

private struct SecondaryLCRow: View {
    let lcName: String
    let isInstalled: Bool
    let showSelfSignerAction: Bool
    let isSelfSignerDisabled: Bool
    let isExportDisabled: Bool
    let onInstallWithSelfSigner: () -> Void
    let onExportOrInstall: () -> Void

    var body: some View {
        if showSelfSignerAction {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(lcName)
                        .font(.body.weight(.medium))
                    Spacer()
                    Label(
                        isInstalled ? "Installed" : "Not Installed",
                        systemImage: isInstalled ? "checkmark.circle.fill" : "circle.dashed"
                    )
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(isInstalled ? Color.green : Color.secondary)
                }

                GlassEffectContainer(spacing: 10) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            selfSignerInstallButton
                            exportIPAButton
                        }
                        VStack(spacing: 8) {
                            selfSignerInstallButton
                            exportIPAButton
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        } else {
            Button {
                onExportOrInstall()
            } label: {
                HStack {
                    Text(lcName)
                    Spacer()
                    Image(systemName: isInstalled ? "checkmark.circle.fill" : "circle.dashed")
                        .foregroundStyle(isInstalled ? Color.green : Color.secondary)
                }
            }
            .disabled(isExportDisabled)
        }
    }

    private var selfSignerInstallButton: some View {
        Button {
            onInstallWithSelfSigner()
        } label: {
            LCGlassButtonLabel(
                title: "Self-Signer",
                systemImage: "arrow.down.circle.fill",
                prominent: true,
                fillsWidth: true
            )
        }
        .buttonStyle(.glassProminent)
        .tint(.blue)
        .controlSize(.regular)
        .disabled(isSelfSignerDisabled)
        .accessibilityLabel("Install \(lcName) with Self-Signer")
    }

    private var exportIPAButton: some View {
        Button {
            onExportOrInstall()
        } label: {
            LCGlassButtonLabel(
                title: "Export IPA",
                systemImage: "square.and.arrow.up",
                prominent: false,
                fillsWidth: true
            )
        }
        .buttonStyle(.glass)
        .tint(.blue)
        .controlSize(.regular)
        .disabled(isExportDisabled)
        .accessibilityLabel("Export \(lcName) IPA")
    }
}

struct LCMultiLCManagementView : View {
    @AppStorage("LCMultiAllowGameCategory") var useGameCategory = false
    @AppStorage("LCMultiAllowGameMode") var allowGameMode = false
    @State var errorShow = false
    @State var errorInfo = ""
    @State var successShow = false
    @State var successInfo = ""

    @State private var showShareSheet = false
    @State private var shareURL : URL? = nil
    @StateObject private var installLC2Alert = AlertHelper<Int>()
    @State private var launchPriorityItems: [LaunchPriorityLC] = []
    @State private var installedSchemes: Set<String> = []
    @State private var installingLCName: String? = nil

    private let signerManager = LCSelfSignerManager.shared
    let storeName = LCUtils.getStoreName()

    private var canInstallWithSelfSigner: Bool {
        signerManager.activeAccount != nil && signerManager.pairingStatus.isPaired
    }

    private var canCreateSecondaryLC: Bool {
        LCUtils.isAppGroupAltStoreLike()
            || (LCUtils.store() == .SelfSigner && LCSharedUtils.appGroupPath() != nil)
    }

    private var shouldShowFreeTeamSlotWarning: Bool {
        if let account = signerManager.activeAccount {
            return !account.isPaidTeam
        }
        return LCUtils.store() != .ADP
    }

    var body: some View {
        Form {
            if shouldShowFreeTeamSlotWarning {
                Section {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.title3)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Free Personal Team 3-Slot Limit")
                                .font(.subheadline.weight(.semibold))
                            Text("Free Apple accounts are limited to 3 active sideloaded apps at once. Installing LiveContainer2 or LiveContainer3 consumes 1 active sideload slot each.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            if signerManager.activeAccount != nil {
                                Text("Currently tracking \(signerManager.sideloadedApps.count) of 3 sideloaded app slots.")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Section {
                ForEach(secondaryLiveContainerNames, id: \.self) { lcName in
                    SecondaryLCRow(
                        lcName: lcName,
                        isInstalled: installedSchemes.contains(lcName.lowercased()),
                        showSelfSignerAction: canInstallWithSelfSigner,
                        isSelfSignerDisabled: installingLCName != nil || !signerManager.canRunDeviceTunnelOperation,
                        isExportDisabled: installingLCName != nil,
                        onInstallWithSelfSigner: {
                            Task { await installWithSelfSigner(name: lcName) }
                        },
                        onExportOrInstall: {
                            Task { await installAnotherLC(name: lcName) }
                        }
                    )
                }

                if let activeName = installingLCName {
                    VStack(alignment: .leading, spacing: 6) {
                        if signerManager.isBusy {
                            ProgressView(value: signerManager.busyProgress)
                        } else {
                            ProgressView()
                        }
                        Text(signerManager.busyMessage.isEmpty ? "Packaging \(activeName)…" : signerManager.busyMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text("lc.settings.multiLCInstall".loc)
            } footer: {
                if canInstallWithSelfSigner, let blockingReason = signerManager.deviceTunnelBlockingReason, installingLCName == nil {
                    Text(blockingReason)
                        .foregroundStyle(.orange)
                } else if LCUtils.store() == .SelfSigner && !canInstallWithSelfSigner {
                    Text("Sign in and pair this device in Self-Signer Account Hub to enable 1-tap installation.")
                }
            }

            Section {
                ForEach(launchPriorityItems) { item in
                    Text(item.displayName)
                }
                .onMove { source, destination in
                    launchPriorityItems.move(fromOffsets: source, toOffset: destination)
                    saveLaunchPriority()
                }
            } header: {
                Text("lc.settings.multiLCLaunchPriority".loc)
            } footer: {
                Text("lc.settings.multiLCLaunchPriorityDesc".loc)
            }

            Section {
                Toggle(isOn: $useGameCategory) {
                    Text("lc.settings.multiLCInstall.useGameCategory".loc)
                }
                Toggle(isOn: $allowGameMode) {
                    Text("lc.settings.multiLCInstall.allowGameMode".loc)
                }
            } header: {
                Text("lc.common.miscellaneous".loc)
            }
        }
        .environment(\.editMode, .constant(.active))
        .onAppear {
            refreshInstalledStatusAndPriority()
        }
        .onForeground {
            refreshInstalledStatusAndPriority()
        }
        .alert("lc.settings.multiLCInstall".loc, isPresented: $installLC2Alert.show) {
            if canInstallWithSelfSigner {
                Button {
                    installLC2Alert.close(result: 3)
                } label: {
                    Text("Install with Self-Signer")
                }
            }

            if UserDefaults.sideStoreExist() {
                Button {
                    installLC2Alert.close(result: 2)
                } label: {
                    Text("lc.settings.multiLCInstall.installWithBuiltInSideStore".loc)
                }
            }

            Button {
                installLC2Alert.close(result: 1)
            } label: {
                Text("lc.common.continue".loc)
            }

            Button("lc.common.cancel".loc, role: .cancel) {
                installLC2Alert.close(result: 0)
            }
        } message: {
            Text("lc.settings.multiLCInstallAlertDesc %@".localizeWithFormat(storeName))
        }
        .alert("lc.common.error".loc, isPresented: $errorShow) {
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: {
            Text(errorInfo)
        }
        .alert("lc.common.success".loc, isPresented: $successShow) {
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: {
            Text(successInfo)
        }
        .sheet(isPresented: $showShareSheet) {
            if let shareURL = shareURL {
                ActivityViewController(activityItems: [shareURL])
            }
        }
        .navigationTitle("lc.settings.multiLC".loc)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func isInstalled(scheme: String) -> Bool {
        if scheme == "livecontainer" {
            return true
        }
        return LCUtils.isAppSchemeInstalled(scheme)
    }

    private func refreshInstalledStatusAndPriority() {
        let installedItems = knownLiveContainers.filter { isInstalled(scheme: $0.scheme) }
        installedSchemes = Set(installedItems.map(\.scheme))
        let installedByScheme = Dictionary(uniqueKeysWithValues: installedItems.map { ($0.scheme, $0) })
        let savedSchemes = LCUtils.appGroupUserDefault.array(forKey: multiLCLaunchPriorityKey) as? [String] ?? []
        var orderedSchemes: [String] = []

        for rawScheme in savedSchemes {
            let scheme = rawScheme.lowercased()
            guard installedSchemes.contains(scheme), !orderedSchemes.contains(scheme) else {
                continue
            }
            orderedSchemes.append(scheme)
        }

        for item in installedItems {
            if !orderedSchemes.contains(item.scheme) {
                orderedSchemes.append(item.scheme)
            }
        }

        launchPriorityItems = orderedSchemes.compactMap { installedByScheme[$0] }
        saveLaunchPriority()
    }

    private func saveLaunchPriority() {
        LCUtils.appGroupUserDefault.set(launchPriorityItems.map(\.scheme), forKey: multiLCLaunchPriorityKey)
    }

    private func validateCanCreateSecondaryLC() -> Bool {
        guard canCreateSecondaryLC else {
            if LCUtils.store() == .SelfSigner {
                errorInfo = "Shared App Group container is unavailable. Re-sign LiveContainer with Self-Signer so its App Group entitlement is active before installing another LiveContainer."
            } else {
                errorInfo = "lc.settings.unsupportedInstallMethod".loc
            }
            errorShow = true
            return false
        }
        return true
    }

    private func archiveSecondaryIPA(name: String) async throws -> URL {
        let includeGameCategory = useGameCategory
        let includeGameMode = allowGameMode
        return try await Task.detached(priority: .userInitiated) {
            var extraInfo: [String: Any] = [:]
            if includeGameCategory {
                extraInfo["LSApplicationCategoryType"] = "public.app-category.games"
            }
            if includeGameMode {
                extraInfo["GCSupportsGameMode"] = true
                extraInfo["LSSupportsGameMode"] = true
            }
            return try LCUtils.archiveIPA(withBundleName: name, includingExtraInfoDict: extraInfo)
        }.value
    }

    private func installWithSelfSigner(name: String) async {
        guard validateCanCreateSecondaryLC() else { return }
        guard canInstallWithSelfSigner else {
            errorInfo = "Sign in and pair this device in Self-Signer Account Hub before installing with Self-Signer."
            errorShow = true
            return
        }
        if let blockingReason = signerManager.deviceTunnelBlockingReason {
            errorInfo = blockingReason
            errorShow = true
            return
        }

        installingLCName = name
        defer { installingLCName = nil }

        do {
            let packedIpaUrl = try await archiveSecondaryIPA(name: name)
            defer { try? FileManager.default.removeItem(at: packedIpaUrl) }

            let record = try await signerManager.sideloadIPA(from: packedIpaUrl)
            refreshInstalledStatusAndPriority()
            successInfo = "\(record.displayName) was installed with Self-Signer."
            successShow = true
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    func installAnotherLC(name: String) async {
        guard validateCanCreateSecondaryLC() else { return }

        guard let result = await installLC2Alert.open(), result != 0 else {
            return
        }

        if result == 3 {
            await installWithSelfSigner(name: name)
            return
        }

        installingLCName = name
        defer { installingLCName = nil }

        do {
            let packedIpaUrl = try await archiveSecondaryIPA(name: name)
            shareURL = packedIpaUrl

            if result == 2 {
                let launchURLStr = packedIpaUrl.absoluteString
                let bookmark = try packedIpaUrl.bookmarkData(
                    options: URL.BookmarkCreationOptions(rawValue: 1 << 11),
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                LCUtils.appGroupUserDefault.set(bookmark, forKey: "LCLaunchExtensionFileBookmark")
                LCUtils.openSideStore(urlStr: launchURLStr)
                return
            }

            showShareSheet = true
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }
}
