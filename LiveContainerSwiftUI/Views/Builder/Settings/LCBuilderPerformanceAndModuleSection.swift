//
//  LCBuilderPerformanceAndModuleSection.swift
//  LiveContainerSwiftUI
//
//  Global Builder Settings sections for Performance & Memory (Jetsam cap,
//  parallel compile jobs, low-memory mode, live cache inspection & 1-tap
//  cleanup), Code Signing status, and Module Auto-Assign preferences.
//

import SwiftUI

struct LCBuilderPerformanceAndModuleSection: View {
    @EnvironmentObject private var sharedModel: SharedModel
    let selectedProjectId: String?

    private let prefs = LCBuilderGlobalPreferences.shared
    private let buildManager = LCStudioBuildManager.shared

    @State private var cacheReport: LCStudioCacheReport = .empty
    @State private var isCleaningCache = false
    @State private var cleanFeedback: String?
    @State private var hasCertificate = false
    @State private var certTeamName: String?
    @State private var certExpirationText: String?

    private var isParallelJobsLockedToOne: Bool {
        prefs.lowMemoryMode || (prefs.memoryCapMB > 0 && prefs.memoryCapMB <= 512)
    }

    private var parallelJobsLockReason: String {
        if prefs.lowMemoryMode && prefs.memoryCapMB > 0 && prefs.memoryCapMB <= 512 {
            return "Locked to 1 parallel job while Low-Memory Mode and a ≤512 MB memory cap are active to avoid iOS Jetsam termination."
        } else if prefs.lowMemoryMode {
            return "Locked to 1 parallel job while Low-Memory Mode is enabled to stay within iOS Jetsam limits."
        } else {
            return "Locked to 1 parallel job while Memory Cap is 512 MB or lower to avoid iOS Jetsam termination."
        }
    }

    private var isAutoAssignNone: Bool {
        prefs.defaultModuleAssignBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var autoAssignedApp: LCAppModel? {
        let bundleID = prefs.defaultModuleAssignBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundleID.isEmpty else { return nil }
        return sharedModel.apps.first { $0.bundleIdentifier == bundleID }
    }

    private var memoryCapBinding: Binding<Int> {
        Binding(
            get: { prefs.memoryCapMB },
            set: { newValue in
                prefs.memoryCapMB = newValue
                if prefs.lowMemoryMode || (newValue > 0 && newValue <= 512) {
                    if prefs.maxParallelJobs != 1 {
                        prefs.maxParallelJobs = 1
                    }
                }
            }
        )
    }

    private var maxJobsBinding: Binding<Int> {
        Binding(
            get: { isParallelJobsLockedToOne ? 1 : prefs.maxParallelJobs },
            set: { newValue in
                prefs.maxParallelJobs = isParallelJobsLockedToOne ? 1 : newValue
            }
        )
    }

    private var lowMemoryBinding: Binding<Bool> {
        Binding(
            get: { prefs.lowMemoryMode },
            set: { newValue in
                prefs.lowMemoryMode = newValue
                if newValue || (prefs.memoryCapMB > 0 && prefs.memoryCapMB <= 512) {
                    if prefs.maxParallelJobs != 1 {
                        prefs.maxParallelJobs = 1
                    }
                }
            }
        )
    }

    private var autoInstallBinding: Binding<Bool> {
        Binding(get: { prefs.autoInstallBuiltModules }, set: { prefs.autoInstallBuiltModules = $0 })
    }

    private var moduleFolderBinding: Binding<String> {
        Binding(get: { prefs.defaultModuleFolder }, set: { prefs.defaultModuleFolder = $0 })
    }

    private var autoEnableBinding: Binding<Bool> {
        Binding(get: { prefs.autoEnableBuiltModules }, set: { prefs.autoEnableBuiltModules = $0 })
    }

    private var assignBundleBinding: Binding<String> {
        Binding(get: { prefs.defaultModuleAssignBundleID }, set: { prefs.defaultModuleAssignBundleID = $0 })
    }

    var body: some View {
        performanceAndMemorySection
        codeSigningSection
        moduleAutoAssignSection
    }

    // MARK: - Performance & Memory

    private var performanceAndMemorySection: some View {
        Section {
            Picker("Memory Cap", selection: memoryCapBinding) {
                Text("Auto").tag(0)
                Text("512 MB").tag(512)
                Text("768 MB").tag(768)
                Text("1.0 GB").tag(1024)
                Text("1.5 GB").tag(1536)
            }

            Stepper(value: maxJobsBinding, in: 0...4) {
                HStack {
                    Text("Max Parallel Jobs")
                    Spacer()
                    if isParallelJobsLockedToOne {
                        Text("1 (Locked)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    } else {
                        Text(prefs.maxParallelJobs == 0 ? "Auto (\(prefs.effectiveCompileJobs))" : "\(prefs.maxParallelJobs)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(isParallelJobsLockedToOne)

            if isParallelJobsLockedToOne {
                Label(parallelJobsLockReason, systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle("Low-Memory Mode", isOn: lowMemoryBinding)

            cacheBreakdownRows

            Button {
                cleanCache(scope: .projectBuild)
            } label: {
                Label("Clean Project Build", systemImage: "eraser.line.dashed")
            }
            .disabled(isCleaningCache || buildManager.isBuilding || selectedProjectId == nil)

            Button {
                cleanCache(scope: .moduleCache)
            } label: {
                Label("Clean Module Caches", systemImage: "eraser.line.dashed")
            }
            .disabled(isCleaningCache || buildManager.isBuilding)

            Button(role: .destructive) {
                cleanCache(scope: .all)
            } label: {
                Label("Clean All Caches", systemImage: "eraser.line.dashed")
            }
            .disabled(isCleaningCache || buildManager.isBuilding)

            if let cleanFeedback {
                Text(cleanFeedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Performance & Memory")
        } footer: {
            Text("Low-Memory Mode drops debug symbols (`-g`) and limits compile jobs to 1 to stay well below iOS Jetsam memory limits.")
        }
        .task(id: selectedProjectId) {
            if isParallelJobsLockedToOne && prefs.maxParallelJobs != 1 {
                prefs.maxParallelJobs = 1
            }
            await refreshCacheReport()
            refreshCertificateStatus()
        }
        .onChange(of: prefs.lowMemoryMode) { _, _ in
            if isParallelJobsLockedToOne && prefs.maxParallelJobs != 1 {
                prefs.maxParallelJobs = 1
            }
        }
        .onChange(of: prefs.memoryCapMB) { _, _ in
            if isParallelJobsLockedToOne && prefs.maxParallelJobs != 1 {
                prefs.maxParallelJobs = 1
            }
        }
    }

    @ViewBuilder
    private var cacheBreakdownRows: some View {
        let footprintMB = Double(LCBuilderGlobalPreferences.currentFootprintBytes()) / 1_048_576.0
        LabeledContent("Process Footprint", value: String(format: "%.1f MB", footprintMB))

        if let selectedBytes = cacheReport.selectedProjectBuildBytes {
            LabeledContent("Active Project Build", value: selectedBytes.formatted(.byteCount(style: .file)))
        }
        LabeledContent("All Project Builds", value: cacheReport.projectBuildsBytes.formatted(.byteCount(style: .file)))
        LabeledContent("Module Caches", value: cacheReport.moduleCacheBytes.formatted(.byteCount(style: .file)))
        LabeledContent("Exports & Temp", value: (cacheReport.exportsBytes + cacheReport.toolchainBytes).formatted(.byteCount(style: .file)))
        LabeledContent("Reclaimable Total", value: cacheReport.totalReclaimableCacheBytes.formatted(.byteCount(style: .file)))
    }

    // MARK: - Code Signing

    private var codeSigningSection: some View {
        Section {
            HStack(spacing: 8) {
                Image(systemName: hasCertificate ? "checkmark.seal.fill" : "signature")
                    .foregroundStyle(hasCertificate ? Color.green : Color.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(hasCertificate ? "LiveContainer Certificate Active" : "Ad-Hoc Signing Active")
                        .font(.subheadline.weight(.semibold))
                    if hasCertificate {
                        let details = [certTeamName, certExpirationText]
                            .compactMap { $0 }
                            .joined(separator: " • ")
                        Text(details.isEmpty ? "Imported JIT-less signing certificate ready." : details)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("No signing certificate imported. Built binaries are ad-hoc signed for local LiveContainer execution.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 2)
        } header: {
            Text("Code Signing")
        }
    }

    // MARK: - Module Auto-Assign

    private var moduleAutoAssignSection: some View {
        Section {
            Toggle("Auto-Install Built Modules", isOn: autoInstallBinding)

            Picker("Destination Folder", selection: moduleFolderBinding) {
                Text("Global Modules/").tag("")
                ForEach(sharedModel.moduleFolderNames, id: \.self) { folder in
                    Text(folder).tag(folder)
                }
            }
            .disabled(!prefs.autoInstallBuiltModules)

            Toggle("Auto-Enable After Build", isOn: autoEnableBinding)
                .disabled(!prefs.autoInstallBuiltModules || isAutoAssignNone)

            if prefs.autoInstallBuiltModules && isAutoAssignNone {
                Text("Select an app in Auto-Assign to App below to enable automatic module activation after build.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Picker("Auto-Assign to App", selection: assignBundleBinding) {
                Text("None").tag("")
                ForEach(sharedModel.apps) { app in
                    Text(app.displayName).tag(app.bundleIdentifier)
                }
            }
            .disabled(!prefs.autoInstallBuiltModules)

            if prefs.autoInstallBuiltModules,
               let targetApp = autoAssignedApp,
               targetApp.uiDontInjectModuleLoader || targetApp.appInfo.dontInjectModuleLoader {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.top, 1)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("ModuleLoader Injection Disabled for \(targetApp.displayName)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text("Built modules will not load in \(targetApp.displayName) until \"Don't Inject ModuleLoader\" is turned off in that app's settings.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Module Auto-Assign")
        } footer: {
            Text("When building a LiveContainer Module (`.dylib`), automatically sign, copy to the selected Modules folder, and optionally assign it to a guest app.")
        }
    }

    // MARK: - Helpers

    private func refreshCacheReport() async {
        cacheReport = await buildManager.inspectCacheStatus(projectId: selectedProjectId)
    }

    private func cleanCache(scope: LCStudioCacheScope) {
        isCleaningCache = true
        Task {
            defer { isCleaningCache = false }
            do {
                let freed = try await buildManager.cleanCaches(
                    scope: scope,
                    projectId: selectedProjectId,
                    sdkVersion: nil
                )
                cacheReport = await buildManager.inspectCacheStatus(projectId: selectedProjectId)
                cleanFeedback = freed > 0
                    ? "Freed \(freed.formatted(.byteCount(style: .file)))."
                    : "Already clean."
            } catch {
                cleanFeedback = error.localizedDescription
            }
        }
    }

    private func refreshCertificateStatus() {
        let present = LCUtils.certificateData() != nil
        hasCertificate = present
        guard present else {
            certTeamName = nil
            certExpirationText = nil
            return
        }
        LCUtils.validateCertificate { _, expirationDate, organizationalUnit, _ in
            Task { @MainActor in
                if let ou = organizationalUnit, !ou.isEmpty {
                    certTeamName = "Team \(ou)"
                }
                if let expirationDate {
                    certExpirationText = "Exp \(expirationDate.formatted(date: .abbreviated, time: .omitted))"
                }
            }
        }
    }
}
