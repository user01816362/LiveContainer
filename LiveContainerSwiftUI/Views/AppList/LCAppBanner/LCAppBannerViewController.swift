//
//  LCAppBannerViewController.swift
//  LiveContainerSwiftUI
//

import Combine
import Foundation
import os
import SwiftUI
import UIKit

struct LCAppBannerConfiguration {
    let model: LCAppModel
    let dynamicColors: Bool
    let darkModeIcon: Bool
    let updateCandidate: LCAppUpdateCandidate?
    let activeDownload: LCDownloadTaskItem?
}


final class LCAppBannerViewController: UIViewController, UIContextMenuInteractionDelegate, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {

    fileprivate let delegate: LCAppBannerDelegate
    private let bannerView = LCAppBannerRootView()
    private(set) var configuration: LCAppBannerConfiguration
    private let exportTemporaryDirectoryLock = OSAllocatedUnfairLock<URL?>(initialState: nil)
    private var sizeCancellable: AnyCancellable?
    private var boundSizeModelKey: String?
    private var downloadProgressCancellable: AnyCancellable?
    private var boundDownloadTaskId: UUID?
    fileprivate var exportGeneration: UUID?

    init(delegate: LCAppBannerDelegate, config: LCAppBannerConfiguration) {
        self.delegate = delegate
        self.configuration = config
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = bannerView
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        preferredContentSize = CGSize(width: 0, height: LCAppBannerRootView.bannerHeight)
        bannerView.runControl.addTarget(self, action: #selector(runButtonTapped), for: .touchUpInside)
        bannerView.updateButton.addTarget(self, action: #selector(updateButtonTapped), for: .touchUpInside)
        bannerView.addInteraction(UIContextMenuInteraction(delegate: self))

        let doubleTapGesture = UITapGestureRecognizer(target: self, action: #selector(bannerDoubleTapped))
        doubleTapGesture.numberOfTapsRequired = 2
        doubleTapGesture.cancelsTouchesInView = false
        bannerView.addGestureRecognizer(doubleTapGesture)

        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.refreshView()
            self.bannerView.invalidateIntrinsicContentSize()
            self.bannerView.setNeedsLayout()
        }

        bindStorageSizeSubscription(for: configuration.model, forceRebind: true)
        bindDownloadProgressSubscription(for: configuration.activeDownload)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        bindStorageSizeSubscription(for: configuration.model)
        LCAppStorageSizeStore.shared.requestScan(for: configuration.model, highPriority: true)
    }

    deinit {
        cleanupExportTemporaryDirectory()
    }

    func update(
        model: LCAppModel,
        dynamicColors: Bool,
        darkModeIcon: Bool,
        updateCandidate: LCAppUpdateCandidate?,
        activeDownload: LCDownloadTaskItem?
    ) {
        loadViewIfNeeded()
        configuration = LCAppBannerConfiguration(
            model: model,
            dynamicColors: dynamicColors,
            darkModeIcon: darkModeIcon,
            updateCandidate: updateCandidate,
            activeDownload: activeDownload
        )
        refreshView()
        let modelChanged = bindStorageSizeSubscription(for: model)
        if modelChanged && viewIfLoaded?.window != nil {
            LCAppStorageSizeStore.shared.requestScan(for: model, highPriority: true)
        }
        bindDownloadProgressSubscription(for: activeDownload)
    }

    @discardableResult
    private func bindStorageSizeSubscription(for model: LCAppModel, forceRebind: Bool = false) -> Bool {
        let modelKey = model.appInfo.relativeBundlePath ?? model.bundleIdentifier
        guard forceRebind || boundSizeModelKey != modelKey || sizeCancellable == nil else {
            return false
        }
        boundSizeModelKey = modelKey
        sizeCancellable?.cancel()

        let cachedSnapshot = LCAppStorageSizeStore.shared.snapshot(for: model)
        bannerView.updateStorageSize(cachedSnapshot, model: model)

        sizeCancellable = LCAppStorageSizeStore.shared.subscribe(for: model) { [weak self] snapshot in
            guard let self else { return }
            self.bannerView.updateStorageSize(snapshot, model: self.configuration.model)
        }
        return true
    }

    private func bindDownloadProgressSubscription(for activeDownload: LCDownloadTaskItem?) {
        guard let task = activeDownload else {
            boundDownloadTaskId = nil
            downloadProgressCancellable?.cancel()
            downloadProgressCancellable = nil
            return
        }
        guard boundDownloadTaskId != task.id || downloadProgressCancellable == nil else {
            return
        }
        boundDownloadTaskId = task.id
        downloadProgressCancellable?.cancel()

        let currentProgress = LCDownloadManager.shared.progressStore.progress(for: task.id)
        bannerView.updateDownloadProgress(currentProgress > 0 ? currentProgress : task.progress)

        downloadProgressCancellable = LCDownloadManager.shared.progressPublisher(for: task.id)
            .sink { [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.bannerView.updateDownloadProgress(progress)
                }
            }
    }

    private func refreshView() {
        bannerView.update(
            model: configuration.model,
            appInfo: configuration.model.appInfo,
            dynamicColors: configuration.dynamicColors,
            darkModeIcon: configuration.darkModeIcon,
            updateCandidate: configuration.updateCandidate,
            activeDownload: configuration.activeDownload,
            traitCollection: traitCollection
        )
    }

    @objc private func bannerDoubleTapped(_ gestureRecognizer: UITapGestureRecognizer) {
        let location = gestureRecognizer.location(in: bannerView.runControl)
        let updateLoc = gestureRecognizer.location(in: bannerView.updateButton)
        guard !bannerView.runControl.point(inside: location, with: nil),
              !(!bannerView.updateButton.isHidden && bannerView.updateButton.point(inside: updateLoc, with: nil)) else {
            return
        }
        openSettings()
    }

    @objc private func updateButtonTapped() {
        if configuration.activeDownload != nil {
            LCDownloadManager.shared.isQueueSheetPresented = true
        } else if DataManager.shared.model.multiLCStatus != 2,
                  let candidate = configuration.updateCandidate {
            AltStoreSourcesViewModel.shared.enqueueUpdate(candidate)
        }
    }

    @objc private func runButtonTapped() {
        if let currentDataFolder = configuration.model.uiSelectedContainer?.folderName,
           MultitaskManager.isUsing(container: currentDataFolder) {
            var found = MultitaskWindowManager.openExistingAppWindow(dataUUID: currentDataFolder)
            if !found {
                found = MultitaskDockManager.shared.bringMultitaskViewToFront(uuid: currentDataFolder)
            }
            if found {
                return
            }
        }

        Task { [weak self] in
            await self?.runApp()
        }
    }

    private func runApp(multitask: Bool? = nil, forceJIT: Bool? = nil) async {
        if configuration.model.appInfo.isLocked && !DataManager.shared.model.isHiddenAppUnlocked {
            do {
                if !(try await LCUtils.authenticateUser()) {
                    return
                }
            } catch {
                showError(error.localizedDescription)
                return
            }
        }

        do {
            try await configuration.model.runApp(multitask: multitask, forceJIT: forceJIT)
        } catch {
            showError(error.localizedDescription)
        }
    }

    private func makeContextMenu() -> UIMenu {
        let model = configuration.model
        let appInfo = model.appInfo
        var menuChildren: [UIMenuElement] = []

        // Update & Version History Menu Section
        let isPrimaryLC = DataManager.shared.model.multiLCStatus != 2
        let versionCount = AltStoreSourcesViewModel.shared.availableVersionCount(forBundleId: model.bundleIdentifier)
        var versionActions: [UIMenuElement] = []
        if isPrimaryLC, let candidate = configuration.updateCandidate {
            versionActions.append(UIAction(
                title: "Update to \(candidate.latestDisplayVersion)",
                image: UIImage(systemName: "arrow.down.circle.fill")
            ) { _ in
                AltStoreSourcesViewModel.shared.enqueueUpdate(candidate)
            })
            versionActions.append(UIAction(
                title: "Ignore Version \(candidate.latestDisplayVersion)",
                image: UIImage(systemName: "eye.slash")
            ) { _ in
                AltStoreSourcesViewModel.shared.ignoreUpdate(candidate)
            })
        }
        if versionCount > 0 || configuration.updateCandidate != nil || appInfo.ignoredUpdateVersion != nil {
            let versionsAction = UIAction(
                title: "Versions…",
                subtitle: versionCount > 0 ? "\(versionCount) available" : nil,
                image: UIImage(systemName: "clock.arrow.circlepath")
            ) { [weak self] _ in
                self?.openVersionHistory()
            }
            versionActions.append(versionsAction)
        }
        if !versionActions.isEmpty {
            let sectionTitle = (isPrimaryLC && configuration.updateCandidate != nil) ? "Update Available" : ""
            menuChildren.append(UIMenu(title: sectionTitle, options: .displayInline, children: versionActions))
        }

        // 1. Containers Picker (Equivalent to a Menu with single selection)
        if model.uiContainers.count > 1 {
            let containerActions = model.uiContainers.map { [weak self] container in
                let displayName = LCAppBannerRootView.displayContainerInfo(for: container, in: model.uiContainers).name
                return UIAction(
                    title: displayName,
                    state: container == model.uiSelectedContainer ? .on : .off
                ) { _ in
                    model.uiSelectedContainer = container
                    self?.refreshView()
                    self?.bannerView.updateStorageSize(LCAppStorageSizeStore.shared.snapshot(for: model), model: model)
                }
            }
            menuChildren.append(UIMenu(title: "Containers", options: .displayInline, children: containerActions))
        }

        // 2. Main Section
        var sectionChildren: [UIMenuElement] = []
        if !model.uiIsShared, model.uiSelectedContainer != nil {
            sectionChildren.append(UIAction(
                title: "lc.appBanner.openDataFolder".loc,
                image: UIImage(systemName: "folder")
            ) { [weak self] _ in
                self?.openDataFolder()
            })
        }

        // Multitask Toggle
        let shouldLaunchInMultitaskMode = model.shouldLaunchInMultitaskMode
        sectionChildren.append(UIAction(
            title: shouldLaunchInMultitaskMode ? "lc.appBanner.run".loc : "lc.appBanner.multitask".loc,
            image: UIImage(systemName: shouldLaunchInMultitaskMode ? "play.fill" : "macwindow.badge.plus")
        ) { [weak self] _ in
            Task { [weak self] in
                await self?.runApp(multitask: !shouldLaunchInMultitaskMode)
            }
        })

        // Smart JIT Launch / LiveProcess Attach
        let jitEnabler = JITEnablerType.resolved(from: LCUtils.appGroupUserDefault)
        let appRequiresJIT = model.uiIsJITNeeded
            || model.uiIs32bit
            || (jitEnabler == .builtIn && model.appInfo.dontSign)
        let runningLiveProcessPID: Int32 = {
            guard let activeContainerUUID = model.uiSelectedContainer?.folderName,
                  let dockApp = MultitaskDockManager.shared.apps.first(where: { $0.appUUID == activeContainerUUID }),
                  let decoratedVC = dockApp.view?._viewDelegate() as? DecoratedAppSceneViewController,
                  let pid = decoratedVC.appSceneVC?.pid,
                  pid > 0 else {
                return 0
            }
            return pid
        }()

        if runningLiveProcessPID > 0 && jitEnabler == .builtIn {
            let targetPID = Int(runningLiveProcessPID)
            sectionChildren.append(UIAction(
                title: "Attach JIT (PID \(targetPID))",
                subtitle: jitEnabler.displayName,
                image: UIImage(systemName: "bolt.badge.checkmark.fill")
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let currentAppInfo = self.configuration.model.appInfo
                    let hostBundleID = Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer"
                    let rawScript = currentAppInfo.jitLaunchScriptJs
                    let script = (rawScript?.isEmpty == false) ? rawScript : nil
                    await LCBuiltInJITService.shared.attachToLiveProcessWithScript(
                        pid: targetPID,
                        bundleID: hostBundleID,
                        appName: currentAppInfo.displayName() ?? "",
                        script: script
                    )
                    if let jitError = LCBuiltInJITService.shared.lastError, !jitError.isEmpty {
                        self.showError(jitError)
                    } else if case .failed(let reason) = LCBuiltInJITService.shared.state {
                        self.showError(reason)
                    }
                }
            })
        } else if jitEnabler != .builtIn
            || LCSelfSignerManager.shared.canRunDeviceTunnelOperation
            || appRequiresJIT {
            let needsBuiltInPairing = jitEnabler == .builtIn && !LCSelfSignerManager.shared.canRunDeviceTunnelOperation
            let subtitle: String
            if needsBuiltInPairing {
                subtitle = "Requires Pairing & Loopback"
            } else if appRequiresJIT {
                subtitle = "Auto-enabled • \(jitEnabler.displayName)"
            } else {
                subtitle = "On-demand • \(jitEnabler.displayName)"
            }
            sectionChildren.append(UIAction(
                title: "Run with JIT",
                subtitle: subtitle,
                image: UIImage(systemName: "bolt.fill")
            ) { [weak self] _ in
                guard let self else { return }
                if jitEnabler == .builtIn && !LCSelfSignerManager.shared.canRunDeviceTunnelOperation {
                    let signer = LCSelfSignerManager.shared
                    if signer.isSecondaryLiveContainer || (signer.isBusy && !signer.isPairingInProgress) {
                        self.showError(signer.deviceTunnelBlockingReason ?? "Built-In JIT requires Pairing & Loopback.")
                    } else {
                        self.openSelfSignerPairing()
                    }
                    return
                }
                Task { @MainActor [weak self] in
                    await self?.runApp(multitask: nil, forceJIT: true)
                }
            })
        }

        sectionChildren.append(UIAction(
            title: "Launch in Debug Studio",
            image: UIImage(systemName: "ladybug.fill")
        ) { _ in
            DataManager.shared.model.activeDebugApp = model
        })

        let addToHomeScreenMenu = UIMenu(
            title: "lc.appBanner.addToHomeScreen".loc,
            image: UIImage(systemName: "plus.app"),
            children: [
                UIAction(title: "lc.appBanner.copyLaunchUrl".loc, image: UIImage(systemName: "link")) { [weak self] _ in
                    self?.copyLaunchUrl()
                },
                UIAction(title: "lc.appBanner.saveAppIcon".loc, image: UIImage(systemName: "square.and.arrow.down")) { [weak self] _ in
                    Task { [weak self] in
                        await self?.saveIcon()
                    }
                },
                UIAction(title: "lc.appBanner.createAppClip".loc, image: UIImage(systemName: "appclip")) { [weak self] _ in
                    Task { [weak self] in
                        await self?.createAppClip()
                    }
                }
            ]
        )
        sectionChildren.append(addToHomeScreenMenu)

        let dataExportDisabled: UIMenuElement.Attributes = model.uiSelectedContainer == nil ? [.disabled] : []
        let metadataEditDisabled: UIMenuElement.Attributes = !isPrimaryLC ? [.disabled] : []
        sectionChildren.append(UIMenu(
            title: "Inspect & Files",
            image: UIImage(systemName: "cpu.fill"),
            children: [
                UIAction(
                    title: "Edit App Info & Metadata",
                    image: UIImage(systemName: "pencil.and.list.clipboard"),
                    attributes: metadataEditDisabled
                ) { [weak self] _ in
                    self?.openAppMetadataEditor()
                },
                UIAction(
                    title: "Edit Info.plist",
                    image: UIImage(systemName: "doc.badge.gearshape"),
                    attributes: metadataEditDisabled
                ) { [weak self] _ in
                    self?.openInfoPlistEditor()
                },
                UIAction(
                    title: "Inspect Binary & Dump",
                    image: UIImage(systemName: "doc.text.magnifyingglass")
                ) { [weak self] _ in
                    self?.openBinaryInspector()
                },
                UIAction(
                    title: "Save Organized Dump…",
                    image: UIImage(systemName: "archivebox.fill")
                ) { [weak self] _ in
                    self?.openOrganizedDumpSheet()
                },
                UIAction(
                    title: "Binary Dump Library",
                    image: UIImage(systemName: "books.vertical.fill")
                ) { [weak self] _ in
                    self?.openDumpLibrary()
                },
                UIAction(
                    title: "Browse App Bundle",
                    image: UIImage(systemName: "folder.fill")
                ) { [weak self] _ in
                    self?.openAppBundleExplorer()
                },
                UIAction(
                    title: "Browse Container Data",
                    image: UIImage(systemName: "externaldrive.fill"),
                    attributes: dataExportDisabled
                ) { [weak self] _ in
                    self?.openContainerExplorer()
                }
            ]
        ))

        sectionChildren.append(UIMenu(
            title: "Export",
            image: UIImage(systemName: "square.and.arrow.up"),
            children: [
                UIAction(
                    title: "Export IPA",
                    image: UIImage(systemName: "shippingbox")
                ) { [weak self] _ in
                    Task { [weak self] in
                        await self?.exportIPA(includeData: false)
                    }
                },
                UIAction(
                    title: "Export Standalone / Modular IPA…",
                    image: UIImage(systemName: "wrench.and.screwdriver")
                ) { [weak self] _ in
                    Task { [weak self] in
                        await self?.openStandaloneIPAEditor()
                    }
                },
                UIAction(
                    title: "Export Data",
                    image: UIImage(systemName: "folder.fill"),
                    attributes: dataExportDisabled
                ) { [weak self] _ in
                    Task { [weak self] in
                        await self?.exportData()
                    }
                },
                UIAction(
                    title: "Export IPA + Data",
                    image: UIImage(systemName: "square.and.arrow.up.on.square"),
                    attributes: dataExportDisabled
                ) { [weak self] _ in
                    Task { [weak self] in
                        await self?.exportIPA(includeData: true)
                    }
                },
                UIAction(
                    title: "Export Dylibs & Frameworks",
                    image: UIImage(systemName: "list.bullet.rectangle")
                ) { [weak self] _ in
                    self?.openDylibAndFrameworkExportSelection()
                }
            ]
        ))

        sectionChildren.append(UIAction(
            title: "Clone App",
            image: UIImage(systemName: "square.on.square")
        ) { [weak self] _ in
            Task { [weak self] in
                await self?.performCloneApp()
            }
        })

        let isAnyContainerRunning = model.uiContainers.contains { container in
            MultitaskManager.isUsing(container: container.folderName)
                || LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) != nil
        }
        let clearCacheAttributes: UIMenuElement.Attributes = (model.isAppRunning || isAnyContainerRunning) ? [.disabled] : []
        sectionChildren.append(UIAction(
            title: "Clear Cache & Temp",
            image: UIImage(systemName: "eraser.line.dashed"),
            attributes: clearCacheAttributes
        ) { [weak self] _ in
            Task { [weak self] in
                await self?.clearCacheAndTemp()
            }
        })

        sectionChildren.append(UIAction(
            title: "lc.tabView.settings".loc,
            image: UIImage(systemName: "gear")
        ) { [weak self] _ in
            self?.openSettings()
        })

        if !model.uiIsShared {
            sectionChildren.append(UIAction(
                title: "lc.appBanner.uninstall".loc,
                image: UIImage(systemName: "trash"),
                attributes: .destructive
            ) { [weak self] _ in
                Task { [weak self] in
                    await self?.uninstall()
                }
            })
        }

        menuChildren.append(UIMenu(
            title: appInfo.relativeBundlePath ?? "",
            options: .displayInline,
            children: sectionChildren
        ))
        return UIMenu(title: "", children: menuChildren)
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            self?.makeContextMenu()
        }
    }

    private func openSettings() {
        delegate.openNavigationView(view: AnyView(LCAppSettingsView(model: configuration.model)))
    }

    private func openSelfSignerPairing() {
        delegate.openNavigationView(view: AnyView(LCSelfSignerPairingVPNView()))
    }

    private func openAppMetadataEditor() {
        delegate.openNavigationView(view: AnyView(LCAppMetadataEditorView(model: configuration.model)))
    }

    private func openInfoPlistEditor() {
        delegate.openNavigationView(view: AnyView(LCAppInfoPlistEditorView(model: configuration.model)))
    }

    private func openBinaryInspector() {
        let appInfo = configuration.model.appInfo
        guard let bundlePath = appInfo.bundlePath() else {
            showError("Cannot locate app bundle path.")
            return
        }
        let bundleURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
        let title = appInfo.displayName() ?? configuration.model.displayName
        delegate.openNavigationView(view: AnyView(
            LCBinaryInspectorView(bundleURL: bundleURL, title: title)
        ))
    }

    private func openOrganizedDumpSheet() {
        let appInfo = configuration.model.appInfo
        guard let bundlePath = appInfo.bundlePath() else {
            showError("Cannot locate app bundle path.")
            return
        }
        let presenter = UIApplication.shared.lcTopmostViewController() ?? self
        guard presenter.presentedViewController == nil else {
            return
        }
        let bundleURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
        let displayName = appInfo.displayName() ?? configuration.model.displayName
        let source = LCDumpSourceTarget(
            sourceURL: bundleURL,
            displayName: displayName,
            bundleIdentifier: LCDumpDisplayHelpers.nonEmpty(appInfo.bundleIdentifier()),
            version: LCDumpDisplayHelpers.nonEmpty(appInfo.version()),
            rootURL: nil,
            needsSecurityScope: false
        )
        let rootView = LCDumpCreateSheet(
            fixedSource: source,
            autoDismissOnCreate: false,
            onDumpCreated: { [weak self, weak presenter] manifest in
                let openDetail: () -> Void = { [weak self] in
                    guard let self else { return }
                    self.delegate.openNavigationView(view: AnyView(
                        LCDumpDetailView(dumpId: manifest.dumpId, initialTitle: manifest.displayName)
                    ))
                }
                if let presented = presenter?.presentedViewController {
                    presented.dismiss(animated: true, completion: openDetail)
                } else {
                    openDetail()
                }
            }
        )
        let controller = UIHostingController(
            rootView: rootView
                .scrollEdgeEffectStyle(.soft, for: .top)
        )
        controller.modalPresentationStyle = .formSheet
        presenter.present(controller, animated: true)
    }

    private func openDumpLibrary() {
        let presenter = UIApplication.shared.lcTopmostViewController() ?? self
        guard presenter.presentedViewController == nil else {
            return
        }
        let rootView = NavigationStack {
            LCDumpLibraryView(showsDoneButton: true)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        let controller = UIHostingController(rootView: rootView)
        controller.modalPresentationStyle = .formSheet
        presenter.present(controller, animated: true)
    }

    private func openAppBundleExplorer() {
        let appInfo = configuration.model.appInfo
        guard let bundlePath = appInfo.bundlePath() else {
            showError("Cannot locate app bundle path.")
            return
        }
        let isSecondary = DataManager.shared.model.multiLCStatus == 2
        let root = LCFileExplorerRoot(
            title: appInfo.displayName() ?? configuration.model.displayName,
            rootURL: URL(fileURLWithPath: bundlePath, isDirectory: true),
            isReadOnly: isSecondary,
            readOnlyReason: isSecondary ? "Secondary LiveContainer" : nil
        )
        delegate.openNavigationView(view: AnyView(LCFileExplorerView(root: root)))
    }

    private func openContainerExplorer() {
        guard let container = configuration.model.uiSelectedContainer else {
            return
        }
        if container.storageBookMark != nil && container.resolvedContainerURL == nil {
            showError(container.bookmarkResolved
                ? "lc.container.externalStorageUnavailable".loc
                : "lc.container.bookmarkResolveInProgress".loc)
            return
        }
        let inUse = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) != nil
        let root = LCFileExplorerRoot(
            title: container.name,
            rootURL: container.containerURL,
            needsSecurityScope: container.storageBookMark != nil,
            isReadOnly: inUse,
            readOnlyReason: inUse ? "Container is Running" : nil
        )
        delegate.openNavigationView(view: AnyView(LCFileExplorerView(root: root)))
    }

    private func openVersionHistory() {
        let presenter = UIApplication.shared.lcTopmostViewController() ?? self
        guard presenter.presentedViewController == nil else {
            return
        }
        let target = LCVersionHistoryTarget(app: configuration.model)
        let rootView = LCAppVersionsView(target: target, isPresentedAsSheet: true)
            .scrollEdgeEffectStyle(.soft, for: .top)
            .environmentObject(DataManager.shared.model)
            .environmentObject(LCDownloadManager.shared)
        let controller = UIHostingController(rootView: rootView)
        controller.modalPresentationStyle = .formSheet
        presenter.present(controller, animated: true)
    }

    private func openDataFolder() {
        guard let folderName = configuration.model.uiSelectedContainer?.folderName,
              let url = URL(string: "shareddocuments://\(LCPath.dataPath.path)/\(folderName)") else {
            return
        }
        UIApplication.shared.open(url)
    }

    private func uninstall() async {
        let appInfo = configuration.model.appInfo
        let displayName = appInfo.displayName() ?? configuration.model.displayName
        let shouldUninstall = await presentConfirmation(
            title: "lc.appBanner.confirmUninstallTitle".loc,
            message: "lc.appBanner.confirmUninstallMsg %@".localizeWithFormat(displayName),
            confirmTitle: "lc.appBanner.uninstall".loc,
            cancelTitle: "lc.common.cancel".loc
        )
        guard shouldUninstall == true else {
            return
        }

        var shouldRemoveAppFolders = false
        let containers = appInfo.containers
        if !containers.isEmpty {
            shouldRemoveAppFolders = await presentConfirmation(
                title: "lc.appBanner.deleteDataTitle".loc,
                message: "lc.appBanner.deleteDataMsg %@".localizeWithFormat(displayName),
                confirmTitle: "lc.common.delete".loc,
                cancelTitle: "lc.common.no".loc
            ) == true
        }

        do {
            guard let bundlePath = appInfo.bundlePath() else {
                throw CocoaError(.fileNoSuchFile)
            }

            let relativeBundlePath = appInfo.relativeBundlePath
            let dataRootURL = LCPath.dataPath
            let containerCleanups: [(dataUUID: String, keychainGroupId: Int, isUniqueGroup: Bool)] = shouldRemoveAppFolders
                ? containers.map { container in
                    let dataUUID = container.folderName
                    let isUniqueGroup = LCContainer.isKeychainGroupIdUnique(container.keychainGroupId, forFolderName: dataUUID)
                    return (dataUUID, container.keychainGroupId, isUniqueGroup)
                }
                : []
            let containerUUIDs = containerCleanups.map(\.dataUUID)

            try await Task.detached(priority: .userInitiated) {
                let fileManager = FileManager.default
                try fileManager.removeItem(atPath: bundlePath)
                for dataUUID in containerUUIDs {
                    try? fileManager.removeItem(at: dataRootURL.appendingPathComponent(dataUUID))
                    try? fileManager.removeItem(at: fileManager.temporaryDirectory.appendingPathComponent(dataUUID, isDirectory: true))
                }
            }.value

            delegate.removeApp(app: configuration.model)
            if let relativeBundlePath {
                LCAppStorageSizeStore.shared.invalidateApp(relativeBundlePath: relativeBundlePath, includeBundle: true)
            }

            for item in containerCleanups {
                LCUtils.removeAppKeychain(
                    dataUUID: item.dataUUID,
                    keychainGroupId: item.keychainGroupId,
                    wipeEntireGroup: item.isUniqueGroup
                )
                LCSharedUtils.removeWebKitDataStore(forContainerUUID: item.dataUUID)
                DataManager.shared.model.appDataFolderNames.removeAll { $0 == item.dataUUID }
                LCAppStorageSizeStore.shared.invalidateContainer(folderName: item.dataUUID)
            }
        } catch {
            showError(error.localizedDescription)
        }
    }

    private func performCloneApp() async {
        let existingPaths = Set(DataManager.shared.model.apps.compactMap { $0.appInfo.relativeBundlePath })
        await cloneApp()
        if let sourcePath = configuration.model.appInfo.relativeBundlePath {
            LCAppStorageSizeStore.shared.invalidateApp(relativeBundlePath: sourcePath, includeBundle: true)
        }
        for app in DataManager.shared.model.apps {
            if let newPath = app.appInfo.relativeBundlePath, !existingPaths.contains(newPath) {
                LCAppStorageSizeStore.shared.invalidateApp(relativeBundlePath: newPath, includeBundle: true)
                LCAppStorageSizeStore.shared.requestScan(for: app, highPriority: true)
            }
        }
    }

    private func clearCacheAndTemp() async {
        let model = configuration.model
        let summary = await LCCacheCleaner.cleanApp(model)
        if let snapshot = LCAppStorageSizeStore.shared.snapshot(for: model) {
            bannerView.updateStorageSize(snapshot, model: model)
        }

        let message: String
        if summary.bytesFreed > 0 {
            let formatted = LCAppStorageSizeStore.formatBytes(summary.bytesFreed)
            if !summary.skippedRunningContainers.isEmpty {
                message = "Freed \(formatted) (\(summary.skippedRunningContainers.count) running container(s) skipped)."
            } else {
                message = "Freed \(formatted)"
            }
        } else if !summary.skippedRunningContainers.isEmpty {
            message = "Skipped running container(s); stop the app first to clear its cache."
        } else if let firstWarning = summary.warnings.first {
            message = firstWarning
        } else {
            message = "Already clean — no cache or temp files found."
        }
        showCleanResultAlert(title: "Cache & Temp Cleared", message: message)
    }

    private func showCleanResultAlert(title: String, message: String) {
        guard let window = viewIfLoaded?.window,
              let presenter = UIApplication.shared.lcTopmostViewController(in: window),
              !presenter.isBeingDismissed,
              presenter.presentedViewController == nil else {
            return
        }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "lc.common.ok".loc, style: .default))
        presenter.present(alert, animated: true)
    }



    private func copyLaunchUrl() {
        guard let relativeBundlePath = configuration.model.appInfo.relativeBundlePath else {
            return
        }

        if let folderName = configuration.model.uiSelectedContainer?.folderName {
            UIPasteboard.general.string = "livecontainer://livecontainer-launch?bundle-name=\(relativeBundlePath)&container-folder-name=\(folderName)"
        } else {
            UIPasteboard.general.string = "livecontainer://livecontainer-launch?bundle-name=\(relativeBundlePath)"
        }
    }

    private func createAppClip() async {
        guard let style = await delegate.promptForGeneratedIconStyle() else {
            return
        }

        do {
            guard let profile = configuration.model.appInfo.generateWebClipConfig(
                withContainerId: configuration.model.uiSelectedContainer?.folderName,
                iconStyle: style
            ) else {
                throw CocoaError(.propertyListWriteInvalid)
            }
            let data = try PropertyListSerialization.data(fromPropertyList: profile, format: .xml, options: 0)
            delegate.installMdm(data: data)
        } catch {
            showError(error.localizedDescription)
        }
    }

    private func saveIcon() async {
        guard let style = await delegate.promptForGeneratedIconStyle() else {
            return
        }

        do {
            guard let image = configuration.model.appInfo.generateLiveContainerWrappedIcon(with: style),
                  let imageData = image.pngData() else {
                throw CocoaError(.fileWriteUnknown)
            }

            cleanupExportTemporaryDirectory()
            let temporaryDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)

            let rawDisplayName = configuration.model.appInfo.displayName() ?? configuration.model.displayName
            let displayName = rawDisplayName.replacingOccurrences(of: "/", with: "_")
            let fileURL = temporaryDirectory.appendingPathComponent("\(displayName) Icon.png")
            try imageData.write(to: fileURL, options: .atomic)
            exportTemporaryDirectoryLock.withLock { $0 = temporaryDirectory }

            guard viewIfLoaded?.window != nil, presentedViewController == nil else {
                cleanupExportTemporaryDirectory()
                return
            }

            let documentPicker = UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)
            documentPicker.delegate = self
            documentPicker.presentationController?.delegate = self
            present(documentPicker, animated: true)
        } catch {
            cleanupExportTemporaryDirectory()
            showError(error.localizedDescription)
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        cleanupExportTemporaryDirectory()
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        cleanupExportTemporaryDirectory()
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        cleanupExportTemporaryDirectory()
    }

    nonisolated private func cleanupExportTemporaryDirectory() {
        let directory = exportTemporaryDirectoryLock.withLock { dir -> URL? in
            let current = dir
            dir = nil
            return current
        }
        guard let directory else {
            return
        }
        try? FileManager.default.removeItem(at: directory)
    }
}
