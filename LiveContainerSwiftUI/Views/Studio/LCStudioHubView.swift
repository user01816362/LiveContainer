//
//  LCStudioHubView.swift
//  LiveContainerSwiftUI
//
//  Unified Liquid Glass Agent & Organized Binary Dumps Hub.
//  Standalone project building & IDE workflows live in LCBuilderHubView
//  and are reachable via the Builder toolbar button or edited-file links.
//

import SwiftUI

struct LCStudioHubView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var sharedModel: SharedModel
    private let manager = LCAgentSessionManager.shared

    @State private var pendingDumpIdToOpen: String? = nil
    @State private var navigationPath = NavigationPath()

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                switch sharedModel.activeStudioSection {
                case .agent:
                    LCAgentChatView(
                        onOpenFileInIDE: { filePath in
                            sharedModel.openBuilder(
                                tab: .editor,
                                projectId: manager.activeProjectId,
                                filePath: filePath
                            )
                        },
                        onOpenDump: { dumpId in
                            pendingDumpIdToOpen = dumpId
                            sharedModel.activeStudioSection = .dumps
                        }
                    )
                    .navigationTitle("")
                    .navigationBarTitleDisplayMode(.inline)

                case .dumps:
                    LCDumpLibraryView(
                        showsDoneButton: false,
                        onAskAgent: { prompt in
                            sharedModel.openAgent(prompt: prompt, floating: false)
                        },
                        initialDumpIdToOpen: pendingDumpIdToOpen,
                        onConsumedInitialDumpId: {
                            pendingDumpIdToOpen = nil
                        }
                    )
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Close Studio")
                }

                ToolbarItem(placement: .principal) {
                    Picker("Studio Section", selection: $sharedModel.activeStudioSection) {
                        ForEach(LCStudioSection.allCases) { section in
                            Text(section.displayName)
                                .tag(section)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 200)
                    .accessibilityLabel("Studio Section")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        sharedModel.openBuilder(tab: sharedModel.activeBuilderTab)
                    } label: {
                        Label("Builder", systemImage: "hammer")
                    }
                    .accessibilityLabel("Open Builder")
                }
            }
        }
        .onChange(of: sharedModel.activeStudioSection) { _, newSection in
            navigationPath = NavigationPath()
            if newSection != .dumps {
                pendingDumpIdToOpen = nil
            }
        }
        .fullScreenCover(item: $sharedModel.activeDebugApp) { debugApp in
            LCDebugStudioView(appModel: debugApp)
        }
        .task {
            manager.buildBridge = LCStudioBuildManager.shared
            manager.ensureLoaded()
        }
        .onAppear {
            manager.ensureLoaded()
        }
    }
}
