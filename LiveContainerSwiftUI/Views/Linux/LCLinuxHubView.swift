//
//  LCLinuxHubView.swift
//  LiveContainerSwiftUI
//
//  Dedicated 5-tab Liquid Glass Linux Workspace Hub (`Terminal`, `Browser`,
//  `Files`, `Systems`, `Settings`) mirroring `LCBuilderHubView`, with cross-tab
//  directory/command/URL routing and `.tabBarMinimizeBehavior(.onScrollDown)`.
//

import SwiftUI

struct LCLinuxHubView: View {
    @EnvironmentObject private var sharedModel: SharedModel
    private let linuxManager = LCLinuxWorkspaceManager.shared
    private let githubService = LCLinuxGitHubService.shared

    @State private var terminalRequestedDirectoryPath: String?
    @State private var terminalRequestedCommand: String?

    var body: some View {
        TabView(selection: $sharedModel.activeLinuxTab) {
            Tab("Terminal", systemImage: "terminal", value: LCLinuxTab.terminal) {
                LCLinuxTerminalTab(
                    requestedDirectoryPath: $terminalRequestedDirectoryPath,
                    requestedCommand: $terminalRequestedCommand,
                    onOpenSystems: {
                        sharedModel.activeLinuxTab = .systems
                    },
                    onDismissHub: dismissHub
                )
            }

            Tab("Browser", systemImage: "globe", value: LCLinuxTab.browser) {
                LCLinuxBrowserTab(onDismissHub: dismissHub)
            }

            Tab("Files", systemImage: "folder", value: LCLinuxTab.files) {
                LCLinuxFilesTab(
                    onOpenInTerminal: { directoryPath in
                        terminalRequestedDirectoryPath = directoryPath
                        sharedModel.activeLinuxTab = .terminal
                    },
                    onOpenSystems: {
                        sharedModel.activeLinuxTab = .systems
                    },
                    onDismissHub: dismissHub
                )
            }

            Tab("Systems", systemImage: "cpu", value: LCLinuxTab.systems) {
                LCLinuxSystemsTab(
                    onOpenTerminal: {
                        sharedModel.activeLinuxTab = .terminal
                    },
                    onDismissHub: dismissHub
                )
            }

            Tab("Settings", systemImage: "slider.horizontal.3", value: LCLinuxTab.settings) {
                LCLinuxSettingsTab(onDismissHub: dismissHub)
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .task {
            linuxManager.ensureLoaded()
            consumeRoutingRequestIfNeeded()
            await githubService.refreshAuthStatus()
        }
        .onAppear {
            linuxManager.ensureLoaded()
            consumeRoutingRequestIfNeeded()
        }
        .onChange(of: sharedModel.linuxRequestedDirectoryPath) { _, _ in
            consumeRoutingRequestIfNeeded()
        }
        .onChange(of: sharedModel.linuxRequestedCommand) { _, _ in
            consumeRoutingRequestIfNeeded()
        }
        .onChange(of: sharedModel.linuxRequestedBrowserURL) { _, _ in
            consumeRoutingRequestIfNeeded()
        }
    }

    private func dismissHub() {
        sharedModel.isLinuxWorkspacePresented = false
    }

    private func consumeRoutingRequestIfNeeded() {
        var didConsumeTerminal = false

        if let requestedDir = sharedModel.linuxRequestedDirectoryPath,
           !requestedDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            terminalRequestedDirectoryPath = requestedDir
            sharedModel.linuxRequestedDirectoryPath = nil
            didConsumeTerminal = true
        }

        if let requestedCmd = sharedModel.linuxRequestedCommand,
           !requestedCmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            terminalRequestedCommand = requestedCmd
            sharedModel.linuxRequestedCommand = nil
            didConsumeTerminal = true
        }

        var didConsumeBrowser = false
        if let requestedURL = sharedModel.linuxRequestedBrowserURL,
           !requestedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sharedModel.linuxRequestedBrowserURL = nil
            LCLinuxBrowserManager.shared.navigate(requestedURL)
            didConsumeBrowser = true
        }

        if didConsumeBrowser && !didConsumeTerminal {
            sharedModel.activeLinuxTab = .browser
        } else if didConsumeTerminal {
            sharedModel.activeLinuxTab = .terminal
        }
    }
}
