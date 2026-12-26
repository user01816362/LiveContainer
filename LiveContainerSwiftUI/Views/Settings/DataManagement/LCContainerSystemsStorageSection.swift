//  LCContainerSystemsStorageSection.swift
//  LiveContainerSwiftUI
//
//  Storage for bootable container systems (Alpine, Debian, Ubuntu, custom OCI
//  and imported rootfs images) and their workspace/shared volumes.

import SwiftUI

struct LCContainerSystemsStorageSection: View {
    @EnvironmentObject private var sharedModel: SharedModel
    @State private var manager = LCLinuxWorkspaceManager.shared
    @State private var workspaceBytes: Int64 = 0
    @State private var sharedBytes: Int64 = 0
    @State private var loading = true
    @State private var refreshID = UUID()

    private var containers: [LCLinuxContainerRecord] {
        manager.containers.sorted { $0.diskBytes > $1.diskBytes }
    }

    private var installedCount: Int {
        manager.containers.filter(\.isInstalled).count
    }

    private var totalBytes: Int64 {
        containers.reduce(Int64(0)) { $0 + $1.diskBytes }
    }

    var body: some View {
        Section("lc.storage.systems.title".loc) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("lc.storage.systems.installed %@".localizeWithFormat(String(installedCount)))
                        .font(.subheadline.weight(.semibold))
                    Text("lc.storage.systems.containers %@".localizeWithFormat(
                        LCAppStorageSizeStore.formatBytes(totalBytes)
                    ))
                    .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if loading { ProgressView().controlSize(.small) }
            }
        }

        Section("lc.storage.systems.volumes".loc) {
            LCStorageVolumeRow(
                icon: "internaldrive",
                title: "lc.storage.systems.workspace".loc,
                detail: LCPath.linuxWorkspacePath.path,
                bytes: workspaceBytes
            )
            LCStorageVolumeRow(
                icon: "folder.badge.person.crop",
                title: "lc.storage.systems.shared".loc,
                detail: LCPath.linuxSharedPath.path,
                bytes: sharedBytes
            )
        }

        if containers.isEmpty {
            Section {
                Text("lc.storage.systems.empty".loc)
                    .foregroundStyle(.secondary)
            }
        } else {
            Section("lc.storage.systems.images".loc) {
                ForEach(containers) { container in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Image(systemName: "cpu")
                                .foregroundStyle(container.isInstalled ? Color.accentColor : Color.secondary)
                                .accessibilityHidden(true)
                            Text(container.name).font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(LCAppStorageSizeStore.formatBytes(container.diskBytes))
                                .font(.subheadline.monospacedDigit())
                        }
                        Text([container.distro.displayName, container.ociReference,
                              container.softwarePreset.displayName]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        if let booted = container.lastBootedAt {
                            Text("lc.storage.systems.lastBoot %@".localizeWithFormat(
                                booted.formatted(date: .abbreviated, time: .shortened)
                            ))
                            .font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }

        Section {
            Button("lc.storage.systems.manage".loc, systemImage: "terminal") {
                sharedModel.openLinuxWorkspace(tab: .systems)
            }
            Button("lc.storage.systems.refresh".loc, systemImage: "arrow.clockwise") {
                refreshID = UUID()
            }
        }
        .task(id: refreshID) { await refresh() }
    }

    private func refresh() async {
        loading = true
        await MainActor.run { manager.refreshContainerDiskUsageAsync() }
        let workspace = LCPath.linuxWorkspacePath
        let shared = LCPath.linuxSharedPath
        let sizes = await Task.detached(priority: .utility) {
            (LCLinuxWorkspaceManager.directorySize(at: workspace),
             LCLinuxWorkspaceManager.directorySize(at: shared))
        }.value
        workspaceBytes = sizes.0 ?? 0
        sharedBytes = sizes.1 ?? 0
        loading = false
    }
}

private struct LCStorageVolumeRow: View {
    let icon: String
    let title: String
    let detail: String
    let bytes: Int64

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline)
                Text(detail).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer()
            Text(LCAppStorageSizeStore.formatBytes(bytes))
                .font(.subheadline.monospacedDigit())
        }
    }
}
