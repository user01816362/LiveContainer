import Foundation
import SwiftUI

struct LCStorageManagementView: View {
    private enum Scope: Int {
        case liveContainer
        case systems
    }

    @EnvironmentObject private var sharedModel: SharedModel
    @StateObject private var model = LCStorageManagementModel()
    @State private var scope: Scope = .liveContainer
    @State private var refreshed = false
    @State private var isCleaning = false
    @State private var showDeepCleanSheet = false
    @State private var cleanSummaryPresented = false
    @State private var cleanSummaryMessage = ""

    var body: some View {
        Form {
            Picker("lc.storage.scope".loc, selection: $scope) {
                Text("lc.storage.scope.lc".loc).tag(Scope.liveContainer)
                Text("lc.storage.scope.systems".loc).tag(Scope.systems)
            }
            .pickerStyle(.segmented)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)

            if scope == .systems {
                LCContainerSystemsStorageSection()
            } else {
                LCStorageSummarySection(
                    breakdown: model.breakdown,
                    isCalculating: model.isCalculating,
                    errorInfo: model.errorInfo
                )

            Section {
                Button {
                    Task { await runSafeClean() }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Label("Clean Cache & Temp", systemImage: "eraser.line.dashed")
                            Text("Safely clears non-running app caches, temp files, and snapshots.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        if isCleaning {
                            ProgressView()
                                .controlSize(.small)
                        } else if let breakdown = model.breakdown {
                            Text(LCAppStorageSizeStore.formatBytes(breakdown.reclaimableCacheAndTempSize))
                                .font(.subheadline)
                                .foregroundStyle(breakdown.reclaimableCacheAndTempSize > 0 ? Color.orange : Color.secondary)
                        }
                    }
                }
                .disabled(isCleaning || model.isCalculating)

                Button {
                    showDeepCleanSheet = true
                } label: {
                    HStack {
                        Label("Deep Clean…", systemImage: "slider.horizontal.3")
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .disabled(isCleaning)
            } header: {
                Text("Cleanup")
            }

            LCInstalledAppsSection(
                breakdown: model.breakdown,
                onStorageChanged: {
                    await refresh()
                }
                )
            }
        }
        .navigationTitle("lc.settings.storageManagement".loc)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await refresh()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await refresh() }
                } label: {
                    if model.isCalculating {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(model.isCalculating || isCleaning)
                .accessibilityLabel("Refresh Storage")
            }
        }
        .sheet(isPresented: $showDeepCleanSheet) {
            LCDeepCleanSheet { summary in
                cleanSummaryMessage = lcFormatCleanSummary(summary)
                cleanSummaryPresented = true
                await refresh()
            }
            .environmentObject(sharedModel)
        }
        .alert("Cleanup Complete", isPresented: $cleanSummaryPresented) {
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: {
            Text(cleanSummaryMessage)
        }
        .task {
            if !refreshed {
                await refresh()
                refreshed = true
            }
        }
    }

    private func refresh() async {
        await model.refresh(apps: sharedModel.apps, hiddenApps: sharedModel.hiddenApps)
    }

    private func runSafeClean() async {
        guard !isCleaning else { return }
        isCleaning = true
        defer { isCleaning = false }

        let summary = await LCCacheCleaner.cleanAllSafe(sharedModel: sharedModel)
        cleanSummaryMessage = lcFormatCleanSummary(summary)
        cleanSummaryPresented = true
        await refresh()
    }
}
