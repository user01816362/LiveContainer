//
//  LCMultitaskSettingView.swift
//  LiveContainer
//
//  Created by s s on 2026/3/21.
//

import SwiftUI

struct LCMultitaskSettingView: View {
    @AppStorage("LCMultitaskMode", store: LCUtils.appGroupUserDefault) var multitaskMode: MultitaskMode = .virtualWindow
    @AppStorage("LCLaunchInMultitaskMode") var launchInMultitaskMode = false
    @AppStorage("LCLaunchMultitaskMaximized") var launchMultitaskMaximized = false
    @AppStorage("LCMultitaskBottomWindowBar", store: LCUtils.appGroupUserDefault) var bottomWindowBar = false
    @AppStorage("LCAutoEndPiP", store: LCUtils.appGroupUserDefault) var autoEndPiP = false
    @AppStorage("LCSkipTerminatedScreen", store: LCUtils.appGroupUserDefault) var skipTerminatedScreen = false
    @AppStorage("LCRestartTerminatedApp", store: LCUtils.appGroupUserDefault) var restartTerminatedApp = false
    @AppStorage("LCMaxOneAppOnStage", store: LCUtils.appGroupUserDefault) var onlyOneAppOnStage = false
    @AppStorage("LCDockWidth", store: LCUtils.appGroupUserDefault) var dockWidth: Double = 80
    @AppStorage("LCDockStartCollapsed", store: LCUtils.appGroupUserDefault) var dockStartCollapsed: Bool = false
    @AppStorage("LCHideCollapsedDock", store: LCUtils.appGroupUserDefault) var hideCollapsedDock: Bool = false
    @AppStorage("LCAutoHideMultitaskDock", store: LCUtils.appGroupUserDefault) var autoHideDock: Bool = false
    @AppStorage("LCAutoHideMultitaskDockDelay", store: LCUtils.appGroupUserDefault) var autoHideDockDelay: Double = 3.0
    @AppStorage("LCRedirectURLToHost", store: LCUtils.appGroupUserDefault) var redirectURLToHost = false
    @AppStorage("LCMultitaskEmulateSpoofViewport", store: LCUtils.appGroupUserDefault) var emulateSpoofViewport = false
    @AppStorage("LCKeepMinimizedAppsActive", store: LCUtils.appGroupUserDefault) var keepMinimizedAppsActive = false
    @AppStorage("LCFollowVideoRotation", store: LCUtils.appGroupUserDefault) var followVideoRotation = false
    
    private var hideCollapsedDockBinding: Binding<Bool> {
        Binding(
            get: { hideCollapsedDock },
            set: { newValue in
                hideCollapsedDock = newValue
                if newValue && autoHideDock {
                    autoHideDock = false
                }
            }
        )
    }

    private var autoHideDockBinding: Binding<Bool> {
        Binding(
            get: { autoHideDock },
            set: { newValue in
                autoHideDock = newValue
                if newValue && hideCollapsedDock {
                    hideCollapsedDock = false
                }
            }
        )
    }

    var body: some View {
        List {
            Section {
                if(UIApplication.shared.supportsMultipleScenes) {
                    Picker(selection: $multitaskMode) {
                        Text("lc.settings.multitaskMode.virtualWindow".loc).tag(MultitaskMode.virtualWindow)
                        Text("lc.settings.multitaskMode.nativeWindow".loc).tag(MultitaskMode.nativeWindow)
                    } label: {
                        Text("lc.settings.multitaskMode".loc)
                    }
                }
                Toggle(isOn: $launchInMultitaskMode) {
                    Text("lc.settings.autoLaunchInMultitaskMode".loc)
                }
                Toggle(isOn: $skipTerminatedScreen) {
                    Text("lc.settings.skipTerminatedScreen".loc)
                }
                if skipTerminatedScreen {
                    Toggle(isOn: $restartTerminatedApp) {
                        Text("lc.settings.restartTerminatedApp".loc)
                    }
                }

                if multitaskMode == .virtualWindow {
                    Toggle(isOn: $launchMultitaskMaximized) {
                        Text("lc.settings.launchMultitaskMaximized".loc)
                    }
                    .onChange(of: launchMultitaskMaximized) { _, isMaximized in
                        if !isMaximized && onlyOneAppOnStage {
                            onlyOneAppOnStage = false
                        }
                    }
                    if launchMultitaskMaximized {
                        Toggle(isOn: $onlyOneAppOnStage) {
                            Text("lc.settings.onlyOneAppOnStage".loc)
                        }
                    }
                    Toggle(isOn: $autoEndPiP) {
                        Text("lc.settings.autoEndPiP".loc)
                    }
                    Toggle(isOn: $bottomWindowBar) {
                        Text("lc.settings.bottomWindowBar".loc)
                    }
                    Toggle(isOn: $redirectURLToHost) {
                        Text("lc.settings.redirectURLToHost".loc)
                    }
                    Toggle(isOn: $followVideoRotation) {
                        Text("lc.settings.followVideoRotation".loc)
                    }

                }
                Toggle(isOn: $emulateSpoofViewport) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("lc.settings.emulateSpoofViewport".loc)
                        Text("lc.settings.emulateSpoofViewportDesc".loc)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if multitaskMode == .virtualWindow {
                Section {
                    Toggle(isOn: $keepMinimizedAppsActive) {
                        Text("Keep Minimized Apps Active")
                    }
                } footer: {
                    Text("When off, minimized virtual windows pause rendering to save battery (Picture in Picture stays active).")
                }

                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("lc.settings.dockWidth".loc)
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("\(Int(dockWidth))px")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                        }
                        Slider(value: $dockWidth, in: 20...120) {
                            Text("lc.settings.dockWidth".loc)
                        }
                        .tint(.accentColor)
                    }
                    .padding(.vertical, 4)
                    Toggle(isOn: $dockStartCollapsed) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("lc.settings.dockStartCollapsed".loc)
                            Text("lc.settings.dockStartCollapsedDesc".loc)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: hideCollapsedDockBinding) {
                        Text("lc.settings.hideCollapsedDock".loc)
                    }
                    Toggle(isOn: autoHideDockBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("lc.settings.autoHideDock".loc)
                            Text("lc.settings.autoHideDockDesc".loc)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if autoHideDock {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("lc.settings.autoHideDockDelay".loc)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text("\(Int(autoHideDockDelay))s")
                                    .foregroundStyle(.secondary)
                                    .font(.caption)
                            }
                            Slider(value: $autoHideDockDelay, in: 1...10, step: 1) {
                                Text("lc.settings.autoHideDockDelay".loc)
                            }
                            .tint(.accentColor)
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text("Floating Dock")
                } footer: {
                    Text("Hide Collapsed Dock and Auto-Hide Dock are mutually exclusive — enabling one automatically turns off the other.")
                }
            }
        }
        .navigationTitle("lc.appBanner.multitask".loc)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: multitaskMode) { _, newMode in
            if newMode == .nativeWindow && redirectURLToHost {
                redirectURLToHost = false
            }
        }
        .onAppear {
            if !launchMultitaskMaximized && onlyOneAppOnStage {
                onlyOneAppOnStage = false
            }
            if multitaskMode == .nativeWindow && redirectURLToHost {
                redirectURLToHost = false
            }
            if hideCollapsedDock && autoHideDock {
                autoHideDock = false
            }
        }
    }
}
