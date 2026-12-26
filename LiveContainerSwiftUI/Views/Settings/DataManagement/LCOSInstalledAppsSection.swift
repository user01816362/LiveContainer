//  LCOSInstalledAppsSection.swift
//  LiveContainerSwiftUI
//
//  Device-wide installed apps and their measured storage, sorted by size.

import SwiftUI

struct LCOSInstalledAppsSection: View {
    private enum Filter: Int {
        case all, user, system
    }

    @State private var apps: [LCOSInstalledApp] = []
    @State private var loading = true
    @State private var query = ""
    @State private var filter: Filter = .all
    @State private var loadID = UUID()

    private var visibleApps: [LCOSInstalledApp] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return apps.filter { app in
            switch filter {
            case .all: break
            case .user: if app.isSystemApp { return false }
            case .system: if !app.isSystemApp { return false }
            }
            guard !trimmed.isEmpty else { return true }
            return app.displayName.lowercased().contains(trimmed)
                || app.bundleID.lowercased().contains(trimmed)
        }
    }

    private var measuredTotal: Int64 {
        apps.reduce(Int64(0)) { $0 + ($1.totalBytes ?? 0) }
    }

    var body: some View {
        Section {
            Picker("lc.storage.osApps.filter".loc, selection: $filter) {
                Text("lc.storage.osApps.all".loc).tag(Filter.all)
                Text("lc.storage.osApps.user".loc).tag(Filter.user)
                Text("lc.storage.osApps.system".loc).tag(Filter.system)
            }
            .pickerStyle(.segmented)

            TextField("lc.storage.osApps.search".loc, text: $query)
                .autocorrectionDisabled().textInputAutocapitalization(.never)

            if loading {
                HStack {
                    ProgressView()
                    Text("lc.storage.osApps.loading".loc)
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if visibleApps.isEmpty {
                Text("lc.storage.osApps.empty".loc)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(visibleApps.prefix(200)) { app in
                    LCOSInstalledAppRow(app: app)
                }
                if visibleApps.count > 200 {
                    Text("lc.storage.osApps.more %@".localizeWithFormat(String(visibleApps.count - 200)))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            HStack {
                Text("lc.storage.osApps.title".loc)
                Spacer()
                if !loading {
                    Text("lc.storage.osApps.count %@ %@".localizeWithFormat(
                        String(apps.count), LCAppStorageSizeStore.formatBytes(measuredTotal)
                    ))
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
        } footer: {
            Text("lc.storage.osApps.footer".loc)
        }
        .task(id: loadID) { await load() }
    }

    private func load() async {
        loading = true
        let result = await LCOSInstalledAppsService.load()
        apps = result
        loading = false
    }
}

private struct LCOSInstalledAppRow: View {
    let app: LCOSInstalledApp

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: app.isSystemApp ? "apple.logo" : "app.badge")
                .foregroundStyle(app.isSystemApp ? Color.secondary : Color.accentColor)
                .frame(width: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(app.displayName).lineLimit(1)
                    if app.isSystemApp {
                        Text("lc.storage.osApps.systemBadge".loc)
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Text([app.bundleID, app.version].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                let detail = sizeDetail
                if !detail.isEmpty {
                    Text(detail).font(.caption2).foregroundStyle(.tertiary)
                }
            }
            Spacer()
            if let total = app.totalBytes {
                Text(LCAppStorageSizeStore.formatBytes(total))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.primary)
            } else {
                Text("—").foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(app.displayName), \(app.bundleID), \(app.totalBytes.map(LCAppStorageSizeStore.formatBytes) ?? "lc.storage.osApps.sizeUnavailable".loc)")
    }

    private var sizeDetail: String {
        var parts: [String] = []
        if let bundle = app.bundleBytes {
            parts.append("lc.storage.osApps.bundle %@".localizeWithFormat(LCAppStorageSizeStore.formatBytes(bundle)))
        }
        if let data = app.dataBytes {
            parts.append("lc.storage.osApps.data %@".localizeWithFormat(LCAppStorageSizeStore.formatBytes(data)))
        }
        return parts.joined(separator: " · ")
    }
}
