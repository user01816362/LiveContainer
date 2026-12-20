//
//  LCSelfSignerJITLauncherView.swift
//  LiveContainerSwiftUI
//
//  Liquid Glass JIT Debugger powered by LCBuiltInJITService (on-device TXM /
//  loopback debugserver attach), LiveProcess discovery, SpringBoard app icons,
//  and LCSelfSignerManager.
//

import SwiftUI
import UIKit

struct LCSelfSignerJITLauncherView: View {
    private let jitService = LCBuiltInJITService.shared
    private let selfSigner = LCSelfSignerManager.shared

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var sharedModel = DataManager.shared.model
    @ObservedObject private var dockManager = MultitaskDockManager.shared

    @State private var selectedScope: LCJITDebuggerScope = .liveContainer
    @State private var deviceAppFilter: LCJITDeviceAppFilter = .debuggableOnly
    @State private var searchText: String = ""
    @State private var isLogsExpanded: Bool = false
    @State private var consoleFilter: LCJITConsoleFilter = .all
    @State private var isManualLaunchSheetPresented: Bool = false
    @State private var manualBundleID: String = ""
    @State private var manualDisplayName: String = ""
    @State private var didCopyLogs: Bool = false
    @State private var toastMessage: String?

    private var canRunJITAction: Bool {
        selfSigner.canRunDeviceTunnelOperation && !jitService.isBusy && !selfSigner.isBusy
    }

    private var activeSessionPID: Int? {
        if case .active(let pid, _, _, _) = jitService.state {
            return pid
        }
        return nil
    }

    private var activeSessionBundleID: String? {
        if case .active(_, let bundleID, _, _) = jitService.state {
            return bundleID
        }
        return nil
    }

    private var activeSessionIcon: UIImage? {
        guard case .active(_, let bundleID, let appName, _) = jitService.state else {
            return nil
        }
        let darkIcon = colorScheme == .dark
        if let external = jitService.icon(forExternalBundleID: bundleID) {
            return external
        }
        let allGuestApps = sharedModel.apps + sharedModel.hiddenApps
        if let matched = allGuestApps.first(where: {
            $0.bundleIdentifier.caseInsensitiveCompare(bundleID) == .orderedSame
                || $0.displayName == appName
        }) {
            return matched.appInfo.iconIsDarkIcon(darkIcon)
        }
        if let dockMatch = dockManager.apps.first(where: {
            $0.appInfo?.bundleIdentifier()?.caseInsensitiveCompare(bundleID) == .orderedSame
                || $0.appName == appName
        }) {
            return dockMatch.appInfo?.iconIsDarkIcon(darkIcon)
        }
        return nil
    }

    // MARK: - LiveContainer Data

    private var runningLiveProcesses: [LCJITRunningLiveProcess] {
        let allGuestApps = sharedModel.apps + sharedModel.hiddenApps
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)

        return dockManager.apps.compactMap { dockApp -> LCJITRunningLiveProcess? in
            guard let hostView = dockApp.view,
                  let decoratedVC = hostView._viewDelegate() as? DecoratedAppSceneViewController,
                  let sceneVC = decoratedVC.appSceneVC,
                  sceneVC.pid > 0 else {
                return nil
            }
            let pid = Int(sceneVC.pid)
            let matchedModel = allGuestApps.first(where: { model in
                model.uiContainers.contains(where: { $0.folderName == dockApp.appUUID })
                    || model.displayName == dockApp.appName
            })
            let resolvedInfo = dockApp.appInfo ?? matchedModel?.appInfo
            let bundleID = resolvedInfo?.bundleIdentifier()
                ?? matchedModel?.bundleIdentifier
                ?? sceneVC.bundleId
                ?? dockApp.appUUID
            let script = (matchedModel?.jitLaunchScriptJs?.isEmpty == false)
                ? matchedModel?.jitLaunchScriptJs
                : nil

            if !query.isEmpty,
               !dockApp.appName.localizedCaseInsensitiveContains(query),
               !bundleID.localizedCaseInsensitiveContains(query),
               !"\(pid)".contains(query) {
                return nil
            }

            return LCJITRunningLiveProcess(
                id: "\(dockApp.appUUID)-\(pid)",
                pid: pid,
                appName: dockApp.appName,
                bundleID: bundleID,
                appInfo: resolvedInfo,
                jitScript: script
            )
        }
    }

    private var filteredLiveContainerApps: [LCAppModel] {
        let base = sharedModel.isHiddenAppUnlocked
            ? (sharedModel.apps + sharedModel.hiddenApps)
            : sharedModel.apps

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let searched = query.isEmpty ? base : base.filter { app in
            app.displayName.localizedCaseInsensitiveContains(query)
                || app.bundleIdentifier.localizedCaseInsensitiveContains(query)
        }

        return searched.sorted { lhs, rhs in
            let lhsPriority = Self.liveContainerPriority(lhs)
            let rhsPriority = Self.liveContainerPriority(rhs)
            if lhsPriority != rhsPriority {
                return lhsPriority > rhsPriority
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    private static func liveContainerPriority(_ app: LCAppModel) -> Int {
        var score = 0
        if app.uiIsJITNeeded { score += 4 }
        if app.uiIs32bit { score += 2 }
        if app.uiDontSign { score += 1 }
        return score
    }

    // MARK: - Device Apps Data

    private var debuggableDeviceCount: Int {
        jitService.installedExternalApps.filter { $0.isDeveloperApp && !$0.isSystemApp }.count
    }

    private var allUserDeviceCount: Int {
        jitService.installedExternalApps.filter { !$0.isSystemApp }.count
    }

    private var filteredDeviceApps: [LCBuiltInJITService.ExternalInstalledApp] {
        let base: [LCBuiltInJITService.ExternalInstalledApp]
        switch deviceAppFilter {
        case .debuggableOnly:
            base = jitService.installedExternalApps.filter { $0.isDeveloperApp && !$0.isSystemApp }
        case .allUserApps:
            base = jitService.installedExternalApps.filter { !$0.isSystemApp }
        case .includeSystem:
            base = jitService.installedExternalApps
        }

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return base }
        return base.filter { app in
            app.displayName.localizedCaseInsensitiveContains(query)
                || app.bundleID.localizedCaseInsensitiveContains(query)
        }
    }

    private var separateErrorMessage: String? {
        guard let err = jitService.lastError, !err.isEmpty else { return nil }
        if case .failed(let reason) = jitService.state, reason == err {
            return nil
        }
        return err
    }

    // MARK: - Body

    var body: some View {
        List {
            if !selfSigner.canRunDeviceTunnelOperation {
                prerequisiteGuardSection
            }

            heroSessionSection

            if let err = separateErrorMessage {
                errorBannerSection(err)
            }

            scopeSwitcherSection

            switch selectedScope {
            case .liveContainer:
                liveContainerScopeSections
            case .deviceApps:
                deviceAppsScopeSection
            }

            LCJITLiveConsoleSection(
                logs: jitService.logs,
                isExpanded: $isLogsExpanded,
                filter: $consoleFilter,
                didCopyLogs: didCopyLogs,
                onCopy: copyLogs,
                onClear: {
                    jitService.clearLogs()
                    toastMessage = "Cleared JIT console."
                }
            )
        }
        .listStyle(.insetGrouped)
        .tint(.blue)
        .scrollBounceBehavior(.basedOnSize)
        .navigationTitle("JIT Debugger")
        .toolbarTitleDisplayMode(.inline)
        .searchable(
            text: $searchText,
            prompt: selectedScope == .liveContainer
                ? "Search guest apps or PIDs"
                : "Search device apps or bundle IDs"
        )
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    isManualLaunchSheetPresented = true
                } label: {
                    Image(systemName: "terminal")
                }
                .disabled(!selfSigner.canRunDeviceTunnelOperation)
                .accessibilityLabel("Launch by Bundle ID")

                Button {
                    Task { await refreshAll() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(jitService.isLoadingApps || !selfSigner.canRunDeviceTunnelOperation)
                .accessibilityLabel("Refresh debugger state")
            }
        }
        .refreshable {
            await refreshAll()
        }
        .task {
            await selfSigner.refreshDiagnostics()
            if selfSigner.canRunDeviceTunnelOperation && jitService.installedExternalApps.isEmpty {
                await jitService.refreshInstalledExternalApps()
            }
        }
        .sheet(isPresented: $isManualLaunchSheetPresented) {
            manualBundleIDSheet
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .lcToast(message: $toastMessage)
    }

    // MARK: - Prerequisite Guard Banner

    private var prerequisiteGuardSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title3)
                        .foregroundStyle(Color.orange)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Device Tunnel Required")
                            .font(.subheadline.weight(.semibold))
                        Text(
                            selfSigner.deviceTunnelBlockingReason
                                ?? "Pair this device and connect the Loopback VPN on Wi-Fi to attach the on-device JIT debugger."
                        )
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                    }
                }

                NavigationLink {
                    LCSelfSignerPairingVPNView()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "network.badge.shield.half.filled")
                        Text("Open Pairing & Loopback")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .tint(.orange)
                .controlSize(.regular)
            }
            .padding(14)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)
        }
    }

    // MARK: - Active Session Hero Card Section

    private var heroSessionSection: some View {
        Section {
            LCJITSessionHeroCard(
                jitService: jitService,
                activeIcon: activeSessionIcon,
                onDetach: {
                    Task {
                        await jitService.detach()
                        toastMessage = "Detached JIT debugger."
                    }
                }
            )
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)
        }
    }

    private func errorBannerSection(_ message: String) -> some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.red)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(Color.red)
                Spacer(minLength: 4)
            }
        }
    }

    // MARK: - Segmented Scope Switcher

    private var scopeSwitcherSection: some View {
        Section {
            Picker("Debugger Scope", selection: $selectedScope) {
                ForEach(LCJITDebuggerScope.allCases) { scope in
                    Text(scope.rawValue).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
            .listRowBackground(Color.clear)
        }
    }

    // MARK: - Scope 1: LiveContainer (Running LiveProcess + Guest Apps)

    @ViewBuilder
    private var liveContainerScopeSections: some View {
        if !runningLiveProcesses.isEmpty {
            Section {
                ForEach(runningLiveProcesses) { proc in
                    LCJITRunningProcessRow(
                        process: proc,
                        icon: proc.appInfo?.iconIsDarkIcon(colorScheme == .dark),
                        isActive: activeSessionPID == proc.pid,
                        isAttachDisabled: !canRunJITAction,
                        onAttach: {
                            Task {
                                await jitService.attachToLiveProcessWithScript(
                                    pid: proc.pid,
                                    bundleID: proc.bundleID,
                                    appName: proc.appName,
                                    script: proc.jitScript
                                )
                            }
                        }
                    )
                }
            } header: {
                Text("Running LiveProcess (\(runningLiveProcesses.count))")
            } footer: {
                Text("Attach directly to an active LiveProcess child PID while LiveContainer stays in the foreground.")
            }
        }

        Section {
            if filteredLiveContainerApps.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text(
                        searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? "No LiveContainer Apps Installed"
                            : "No Matching LiveContainer Apps"
                    )
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.secondary)
                    Text("Import an IPA in the Apps tab to launch guest apps with built-in JIT.")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
                .padding(.vertical, 4)
            } else {
                ForEach(filteredLiveContainerApps) { app in
                    LCJITLiveContainerAppRow(
                        app: app,
                        icon: app.appInfo.iconIsDarkIcon(colorScheme == .dark),
                        isActive: activeSessionBundleID?.caseInsensitiveCompare(app.bundleIdentifier) == .orderedSame,
                        isRunDisabled: !selfSigner.canRunDeviceTunnelOperation || jitService.isBusy || app.isAppRunning,
                        onRun: {
                            runLiveContainerAppWithJIT(app)
                        }
                    )
                }
            }
        } header: {
            Text("LiveContainer Apps (\(filteredLiveContainerApps.count))")
        } footer: {
            Text("Apps marked JIT, 32-bit, or Unsigned are sorted to the top. Tapping Run launches the guest app in a LiveProcess with JIT enabled.")
        }
    }

    // MARK: - Scope 2: Device Apps (Debuggable Filter + SpringBoard Icons)

    private var deviceAppsScopeSection: some View {
        Section {
            HStack(spacing: 8) {
                Text("Filter")
                    .font(.subheadline)
                    .foregroundStyle(Color.secondary)
                Spacer()
                Menu {
                    ForEach(LCJITDeviceAppFilter.allCases) { mode in
                        Button {
                            deviceAppFilter = mode
                        } label: {
                            let label = "\(mode.rawValue) (\(countForFilter(mode)))"
                            if deviceAppFilter == mode {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: deviceAppFilter.systemImage)
                        Text(deviceAppFilter.rawValue)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.blue)
                }
            }

            if jitService.isLoadingApps {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Querying installed device apps…")
                        .font(.subheadline)
                        .foregroundStyle(Color.secondary)
                }
                .padding(.vertical, 4)
            } else if filteredDeviceApps.isEmpty {
                deviceAppsEmptyState
            } else {
                ForEach(filteredDeviceApps) { app in
                    LCJITExternalAppRow(
                        app: app,
                        icon: jitService.icon(forExternalBundleID: app.bundleID),
                        runningPID: jitService.runningExternalPIDByBundleID[app.bundleID],
                        isLaunchDisabled: !canRunJITAction,
                        isActiveApp: activeSessionBundleID?.caseInsensitiveCompare(app.bundleID) == .orderedSame,
                        onLaunch: {
                            Task {
                                await jitService.launchExternalAppWithJIT(app)
                            }
                        },
                        onAttachRunning: { pid in
                            Task {
                                await jitService.attachToExternalProcess(
                                    pid: pid,
                                    bundleID: app.bundleID,
                                    appName: app.displayName
                                )
                            }
                        },
                        onCopyBundleID: {
                            UIPasteboard.general.string = app.bundleID
                            toastMessage = "Copied \(app.bundleID)"
                        }
                    )
                }
            }

            Button {
                isManualLaunchSheetPresented = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "terminal.fill")
                    Text("Launch Custom Bundle ID…")
                }
                .font(.subheadline.weight(.medium))
            }
            .disabled(!selfSigner.canRunDeviceTunnelOperation)
        } header: {
            Text("Device Apps (\(filteredDeviceApps.count))")
        } footer: {
            Text("Debuggable Only shows developer-signed / sideloaded apps (with get-task-allow) that iOS permits JIT attachment on. Long-press a running app to attach to its live PID.")
        }
    }

    private var deviceAppsEmptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(deviceEmptyHeadline)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color.secondary)

            Text(deviceEmptyDetail)
                .font(.caption)
                .foregroundStyle(Color.secondary)

            HStack(spacing: 8) {
                if selfSigner.canRunDeviceTunnelOperation {
                    Button {
                        Task { await jitService.refreshInstalledExternalApps() }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.clockwise")
                            Text("Refresh Apps")
                        }
                        .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }

                if deviceAppFilter == .debuggableOnly && allUserDeviceCount > 0 {
                    Button {
                        deviceAppFilter = .allUserApps
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "square.grid.2x2")
                            Text("Show All User Apps")
                        }
                        .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
            }
            .padding(.top, 2)
        }
        .padding(.vertical, 4)
    }

    private var deviceEmptyHeadline: String {
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "No Matching Device Apps"
        }
        if jitService.installedExternalApps.isEmpty {
            return "No Device Apps Loaded"
        }
        if deviceAppFilter == .debuggableOnly {
            return "No Debuggable Device Apps Found"
        }
        return "No Apps in Selected Filter"
    }

    private var deviceEmptyDetail: String {
        if !selfSigner.canRunDeviceTunnelOperation {
            return "Connect Loopback VPN and pair this device first to query installed apps."
        }
        if deviceAppFilter == .debuggableOnly && !jitService.installedExternalApps.isEmpty {
            return "App Store and system apps are hidden because they lack get-task-allow. Switch the filter above to inspect all installed apps, or use the LiveContainer tab."
        }
        return "Pull down to refresh the device app list, or launch any debuggable app by Bundle ID."
    }

    private func countForFilter(_ mode: LCJITDeviceAppFilter) -> Int {
        switch mode {
        case .debuggableOnly: debuggableDeviceCount
        case .allUserApps: allUserDeviceCount
        case .includeSystem: jitService.installedExternalApps.count
        }
    }

    // MARK: - Manual Bundle ID Launch Sheet

    private var manualBundleIDSheet: some View {
        let trimmedID = manualBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchedCachedApp = jitService.installedExternalApps.first {
            !trimmedID.isEmpty && $0.bundleID.caseInsensitiveCompare(trimmedID) == .orderedSame
        }
        let isSelfBundle = {
            guard let selfID = Bundle.main.bundleIdentifier, !selfID.isEmpty, !trimmedID.isEmpty else {
                return false
            }
            return trimmedID.caseInsensitiveCompare(selfID) == .orderedSame
        }()

        return NavigationStack {
            Form {
                Section {
                    TextField("com.example.app", text: $manualBundleID)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)

                    TextField("Display Name (optional)", text: $manualDisplayName)
                        .textInputAutocapitalization(.words)
                } header: {
                    Text("Target Application")
                } footer: {
                    Text("Enter the exact CFBundleIdentifier of a developer-signed app installed on this device.")
                }

                if isSelfBundle {
                    Section {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.octagon.fill")
                                .foregroundStyle(Color.red)
                                .accessibilityHidden(true)
                            Text("Self-attach blocked: debugging LiveContainer's own bundle ID deadlocks XNU. Launch guest apps from the LiveContainer tab instead.")
                                .font(.caption)
                                .foregroundStyle(Color.red)
                        }
                    }
                } else if let matched = matchedCachedApp, !matched.isDeveloperApp {
                    Section {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Color.orange)
                                .accessibilityHidden(true)
                            Text("Warning: \(matched.displayName) (\(matched.bundleID)) appears to be a non-debuggable App Store or system app (missing get-task-allow). iOS will likely reject JIT attachment.")
                                .font(.caption)
                                .foregroundStyle(Color.orange)
                        }
                    }
                }

                Section {
                    Button {
                        let bundleID = trimmedID
                        let display = manualDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
                        isManualLaunchSheetPresented = false
                        Task {
                            await jitService.launchExternalAppWithJIT(
                                bundleID: bundleID,
                                displayName: display.isEmpty ? nil : display
                            )
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "bolt.fill")
                            Text("Launch with JIT")
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.blue)
                    .controlSize(.large)
                    .disabled(trimmedID.isEmpty || isSelfBundle || !canRunJITAction)
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            }
            .navigationTitle("Launch by Bundle ID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        isManualLaunchSheetPresented = false
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private func runLiveContainerAppWithJIT(_ app: LCAppModel) {
        Task {
            do {
                try await app.runApp(forceJIT: true)
            } catch {
                toastMessage = error.localizedDescription
            }
        }
    }

    private func refreshAll() async {
        await selfSigner.refreshDiagnostics()
        guard selfSigner.canRunDeviceTunnelOperation else { return }
        await jitService.refreshInstalledExternalApps()
    }

    private func copyLogs() {
        UIPasteboard.general.string = jitService.logs.joined(separator: "\n")
        didCopyLogs = true
        toastMessage = "Copied JIT console."
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            didCopyLogs = false
        }
    }
}
