//
//  LCLinuxTerminalTab.swift
//  LiveContainerSwiftUI
//
//  Multi-session Metal Ghostty terminal tab with iOS 27 `.reorderable()` Liquid
//  Glass capsule tab strip, opacity-switched persistent sessions, Find dock
//  (⌘F), New/Close Session (⌘T / ⌘W), Quick Command Shortcuts, Ask Agent float
//  button, and a 1-tap boot/download empty state.
//

import SwiftUI

/// Non-`@Observable` reference cache so looking up or lazily creating a
/// session's imperative surface handle during `View.body` never mutates SwiftUI
/// `@State` during a view update pass.
@MainActor
private final class TerminalHandleCache {
    private var storage: [UUID: LCLinuxTerminalSurfaceHandle] = [:]

    func handle(for id: UUID) -> LCLinuxTerminalSurfaceHandle {
        if let existing = storage[id] {
            return existing
        }
        let created = LCLinuxTerminalSurfaceHandle()
        storage[id] = created
        return created
    }

    func remove(id: UUID) {
        storage.removeValue(forKey: id)
    }

    func prune(keeping validIDs: Set<UUID>) {
        storage = storage.filter { validIDs.contains($0.key) }
    }
}

struct LCLinuxTerminalTab: View {
    @EnvironmentObject private var sharedModel: SharedModel
    @Binding var requestedDirectoryPath: String?
    @Binding var requestedCommand: String?
    let onOpenSystems: () -> Void
    let onDismissHub: () -> Void

    private let linuxManager = LCLinuxWorkspaceManager.shared

    @State private var handleCache = TerminalHandleCache()
    @State private var showFindDock = false
    @State private var isBootingOrSpawning = false

    private var activeSessionID: UUID? {
        if let id = linuxManager.activeSessionId,
           linuxManager.sessions.contains(where: { $0.id == id }) {
            return id
        }
        return linuxManager.sessions.first?.id
    }

    private var activeSession: LCLinuxTerminalSession? {
        guard let activeSessionID else { return nil }
        return linuxManager.sessions.first(where: { $0.id == activeSessionID })
    }

    private var activeHandle: LCLinuxTerminalSurfaceHandle? {
        guard let activeSessionID else { return nil }
        return handle(for: activeSessionID)
    }

    private var selectedOrFirstContainer: LCLinuxContainerRecord? {
        if let active = linuxManager.activeContainer {
            return active
        }
        if let selectedId = linuxManager.selectedContainerId,
           let match = linuxManager.containers.first(where: { $0.id == selectedId }) {
            return match
        }
        return linuxManager.containers.first
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if linuxManager.isRunning && !linuxManager.sessions.isEmpty {
                    sessionTabBar

                    ZStack(alignment: .top) {
                        ZStack {
                            ForEach(linuxManager.sessions) { session in
                                let isActive = (session.id == activeSessionID)
                                LCLinuxTerminalSurfaceView(
                                    session: session,
                                    handle: handle(for: session.id),
                                    isActive: isActive,
                                    preferences: linuxManager.preferences
                                )
                                .opacity(isActive ? 1 : 0)
                                .allowsHitTesting(isActive)
                                .accessibilityHidden(!isActive)
                            }
                        }

                        if showFindDock, let activeHandle, let activeSessionID {
                            LCLinuxFindDockView(handle: activeHandle) {
                                withAnimation(.snappy(duration: 0.2)) {
                                    showFindDock = false
                                }
                            }
                            .id(activeSessionID)
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    emptyOrTransitionState
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(navigationTitleText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            .onAppear {
                pruneStaleHandles()
                consumePendingCommandIfReady()
            }
            .onChange(of: linuxManager.sessions.map(\.id)) { _, _ in
                pruneStaleHandles()
            }
            .onChange(of: linuxManager.isRunning) { _, isRunning in
                if isRunning {
                    consumePendingCommandIfReady()
                } else {
                    showFindDock = false
                }
            }
            .onChange(of: requestedDirectoryPath) { _, _ in
                consumePendingCommandIfReady()
            }
            .onChange(of: requestedCommand) { _, _ in
                consumePendingCommandIfReady()
            }
        }
    }

    private var navigationTitleText: String {
        if let active = linuxManager.activeContainer {
            return active.name
        }
        return "Terminal"
    }

    // MARK: - Reorderable Liquid Glass Session Tab Strip

    private var sessionTabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(linuxManager.sessions) { session in
                        sessionTabCapsule(for: session)
                    }
                    .reorderable()
                }
                .reorderContainer(for: LCLinuxTerminalSession.self) { difference in
                    var orderedIDs = linuxManager.sessions.map(\.id)
                    applySessionReorder(difference, to: &orderedIDs)
                    linuxManager.reorderSessions(orderedIDs)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background(.bar)
    }

    private func sessionTabCapsule(for session: LCLinuxTerminalSession) -> some View {
        let isSelected = (session.id == activeSessionID)
        return HStack(spacing: 6) {
            Button {
                linuxManager.activeSessionId = session.id
                handle(for: session.id).focus()
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(session.isAlive ? Color.green : Color.secondary)
                        .frame(width: 6, height: 6)
                    Text(session.title.isEmpty ? "shell" : session.title)
                        .font(.caption.weight(isSelected ? .semibold : .medium))
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)

            if linuxManager.sessions.count > 1 {
                Button {
                    closeSession(session.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .padding(3)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close \(session.title)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
        .glassEffect(isSelected ? .regular.tint(.accentColor.opacity(0.22)) : .regular, in: .capsule)
        .contextMenu {
            Button("New Session", systemImage: "plus") {
                createNewSession()
            }
            Button("Close Session", systemImage: "xmark", role: .destructive) {
                closeSession(session.id)
            }
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button(action: onDismissHub) {
                Image(systemName: "xmark")
            }
            .accessibilityLabel("Close Linux Workspace")
        }

        ToolbarItemGroup(placement: .topBarTrailing) {
            if linuxManager.isRunning {
                Menu {
                    if linuxManager.preferences.shortcuts.isEmpty {
                        Text("Add command shortcuts in Settings")
                    } else {
                        ForEach(linuxManager.preferences.shortcuts) { shortcut in
                            Button {
                                runShortcut(shortcut)
                            } label: {
                                Label(shortcut.name, systemImage: shortcut.systemImage.isEmpty ? "terminal" : shortcut.systemImage)
                            }
                        }
                    }

                    Divider()

                    Button {
                        createNewSession()
                    } label: {
                        Label("New Session", systemImage: "plus.rectangle")
                    }
                    .keyboardShortcut("t", modifiers: .command)

                    if let activeSessionID {
                        Button(role: .destructive) {
                            closeSession(activeSessionID)
                        } label: {
                            Label("Close Session", systemImage: "xmark.rectangle")
                        }
                        .keyboardShortcut("w", modifiers: .command)
                    }
                } label: {
                    Image(systemName: "bolt.fill")
                }
                .accessibilityLabel("Quick Command Shortcuts")

                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        showFindDock.toggle()
                    }
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .keyboardShortcut("f", modifiers: .command)
                .accessibilityLabel(showFindDock ? "Hide Find Dock" : "Find in Scrollback")

                Button {
                    createNewSession()
                } label: {
                    Image(systemName: "plus")
                }
                .keyboardShortcut("t", modifiers: .command)
                .accessibilityLabel("New Terminal Session")
            }

            Button {
                sharedModel.openAgent(prompt: nil, floating: true)
            } label: {
                Image(systemName: "sparkles")
            }
            .accessibilityLabel("Ask Agent")
            .accessibilityHint("Opens the floating AI Agent overlay.")
        }
    }

    // MARK: - Empty / Boot / Provisioning Card

    @ViewBuilder
    private var emptyOrTransitionState: some View {
        ScrollView {
            VStack(spacing: 20) {
                Spacer(minLength: 44)

                switch linuxManager.runtimeState {
                case .provisioning(let message, let progress):
                    statusCard(
                        icon: "arrow.down.circle.fill",
                        tint: .accentColor,
                        title: "Installing Linux OS",
                        subtitle: message.isEmpty ? "Downloading and extracting root filesystem…" : message
                    ) {
                        if progress > 0 {
                            ProgressView(value: min(max(progress, 0), 1))
                                .progressViewStyle(.linear)
                            Text("\(Int(min(max(progress, 0), 1) * 100))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            ProgressView()
                        }
                    }

                case .booting(let message):
                    statusCard(
                        icon: "bolt.horizontal.circle.fill",
                        tint: .orange,
                        title: "Booting Linux Kernel",
                        subtitle: message.isEmpty ? "Starting virtualized Linux environment…" : message
                    ) {
                        ProgressView()
                            .controlSize(.regular)
                    }

                case .stopping:
                    statusCard(
                        icon: "power.circle.fill",
                        tint: .orange,
                        title: "Stopping Linux OS",
                        subtitle: "Flushing filesystems and shutting down active sessions…"
                    ) {
                        ProgressView()
                    }

                case .running:
                    statusCard(
                        icon: "terminal.fill",
                        tint: .green,
                        title: "\(linuxManager.activeContainer?.name ?? "Linux") is Running",
                        subtitle: "Open an interactive shell session powered by Metal Ghostty."
                    ) {
                        Button {
                            createNewSession()
                        } label: {
                            Label("New Terminal Session", systemImage: "plus")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isBootingOrSpawning)
                    }

                case .failed(let reason):
                    statusCard(
                        icon: "exclamationmark.triangle.fill",
                        tint: .red,
                        title: "Linux Runtime Error",
                        subtitle: reason
                    ) {
                        if let target = selectedOrFirstContainer {
                            Button {
                                bootContainer(target)
                            } label: {
                                Label("Retry Boot \(target.name)", systemImage: "arrow.clockwise")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isBootingOrSpawning)
                        }
                        HStack(spacing: 8) {
                            Button("Manage Systems", action: onOpenSystems)
                                .buttonStyle(.bordered)
                            Button {
                                UIPasteboard.general.string = reason
                            } label: {
                                Label("Copy", systemImage: "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                case .stopped:
                    if let target = selectedOrFirstContainer {
                        statusCard(
                            icon: target.distro.systemImage,
                            tint: .accentColor,
                            title: target.name,
                            subtitle: "\(target.distro.displayName) · \(target.memoryLimitMB) MB RAM · \(target.cpuCount) vCPU"
                        ) {
                            if linuxManager.containers.count > 1 {
                                Picker("Linux OS", selection: Binding(
                                    get: { linuxManager.selectedContainerId ?? target.id },
                                    set: { linuxManager.selectedContainerId = $0 }
                                )) {
                                    ForEach(linuxManager.containers) { container in
                                        Text(container.name).tag(container.id)
                                    }
                                }
                                .pickerStyle(.menu)
                            }

                            Button {
                                bootContainer(target)
                            } label: {
                                Label("Boot \(target.name)", systemImage: "play.fill")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isBootingOrSpawning)

                            Button("Manage or Download OS", action: onOpenSystems)
                                .font(.subheadline)
                                .buttonStyle(.bordered)
                        }
                    } else {
                        statusCard(
                            icon: "terminal",
                            tint: .accentColor,
                            title: "No Linux OS Installed",
                            subtitle: "Download a lightweight optional Linux system like Alpine or Debian to run native CLI tools, Git, and GitHub CLI right on device."
                        ) {
                            Button {
                                onOpenSystems()
                            } label: {
                                Label("Download an OS", systemImage: "arrow.down.circle.fill")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }

                Spacer(minLength: 44)
            }
            .padding(.horizontal, 20)
        }
    }

    private func statusCard<Actions: View>(
        icon: String,
        tint: Color,
        title: String,
        subtitle: String,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            VStack(spacing: 10) {
                actions()
            }
            .padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: 420)
        .glassEffect(.regular, in: .rect(cornerRadius: 24, style: .continuous))
    }

    // MARK: - Actions & Helpers

    private func handle(for id: UUID) -> LCLinuxTerminalSurfaceHandle {
        handleCache.handle(for: id)
    }

    private func pruneStaleHandles() {
        let validIDs = Set(linuxManager.sessions.map(\.id))
        handleCache.prune(keeping: validIDs)
    }

    private func bootContainer(_ container: LCLinuxContainerRecord) {
        guard !isBootingOrSpawning else { return }
        isBootingOrSpawning = true
        Task {
            defer { isBootingOrSpawning = false }
            do {
                try await linuxManager.startOS(containerId: container.id)

                let dir = requestedDirectoryPath?.trimmingCharacters(in: .whitespacesAndNewlines)
                let cmd = requestedCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
                let hasDir = !(dir?.isEmpty ?? true)
                let hasCmd = !(cmd?.isEmpty ?? true)

                if hasDir || hasCmd {
                    requestedDirectoryPath = nil
                    requestedCommand = nil
                    if let existing = activeSession {
                        sendPending(dir: hasDir ? dir : nil, cmd: hasCmd ? cmd : nil, to: existing)
                    } else if linuxManager.sessions.isEmpty {
                        let created = try await linuxManager.createSession(
                            workingDirectory: hasDir ? dir : nil,
                            initialCommand: hasCmd ? cmd : nil
                        )
                        linuxManager.activeSessionId = created.id
                    }
                } else if linuxManager.sessions.isEmpty {
                    let created = try await linuxManager.createSession()
                    linuxManager.activeSessionId = created.id
                }
            } catch {
                LCLinuxAlertPresenter.shared.report(error, title: "Linux Terminal")
            }
        }
    }

    private func createNewSession(workingDirectory: String? = nil, initialCommand: String? = nil) {
        Task {
            do {
                let session = try await linuxManager.createSession(
                    workingDirectory: workingDirectory,
                    initialCommand: initialCommand
                )
                linuxManager.activeSessionId = session.id
            } catch {
                LCLinuxAlertPresenter.shared.report(error, title: "Linux Terminal")
            }
        }
    }

    private func closeSession(_ id: UUID) {
        handleCache.remove(id: id)
        linuxManager.closeSession(id: id)
        if linuxManager.sessions.isEmpty {
            showFindDock = false
        }
    }

    private func runShortcut(_ shortcut: LCLinuxCommandShortcut) {
        let dir = shortcut.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let cmd = shortcut.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        let fullCommand = dir.isEmpty ? cmd : "cd \(LCLinuxShellQuote.quote(dir)) && \(cmd)"
        if let session = activeSession {
            session.sendCommand(fullCommand)
        } else {
            createNewSession(workingDirectory: dir.isEmpty ? nil : dir, initialCommand: cmd)
        }
    }

    private func consumePendingCommandIfReady() {
        let dir = requestedDirectoryPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cmd = requestedCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasDir = !(dir?.isEmpty ?? true)
        let hasCmd = !(cmd?.isEmpty ?? true)
        guard hasDir || hasCmd else { return }

        // If a boot/spawn task is already running, it will consume the pending
        // request once `startOS` completes without spawning a duplicate session.
        guard !isBootingOrSpawning else { return }

        guard linuxManager.isRunning else {
            if let target = selectedOrFirstContainer, case .stopped = linuxManager.runtimeState {
                bootContainer(target)
            }
            return
        }

        requestedDirectoryPath = nil
        requestedCommand = nil

        if let session = activeSession {
            sendPending(dir: hasDir ? dir : nil, cmd: hasCmd ? cmd : nil, to: session)
        } else {
            createNewSession(
                workingDirectory: hasDir ? dir : nil,
                initialCommand: hasCmd ? cmd : nil
            )
        }
    }

    private func sendPending(dir: String?, cmd: String?, to session: LCLinuxTerminalSession) {
        if let dir, let cmd {
            session.sendCommand("cd \(LCLinuxShellQuote.quote(dir)) && \(cmd)")
        } else if let dir {
            session.sendCommand("cd \(LCLinuxShellQuote.quote(dir))")
        } else if let cmd {
            session.sendCommand(cmd)
        }
    }

    private func applySessionReorder(
        _ difference: ReorderDifference<UUID, ReorderableSingleCollectionIdentifier>,
        to ids: inout [UUID]
    ) {
        let moving = Set(difference.sources)
        guard !moving.isEmpty else { return }
        var moved: [UUID] = []
        moved.reserveCapacity(moving.count)
        ids.removeAll { id in
            guard moving.contains(id) else { return false }
            moved.append(id)
            return true
        }
        switch difference.destination.position {
        case .before(let targetID):
            let idx = ids.firstIndex(of: targetID) ?? ids.endIndex
            ids.insert(contentsOf: moved, at: idx)
        case .end:
            ids.append(contentsOf: moved)
        }
    }

}
