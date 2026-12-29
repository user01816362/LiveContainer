import Foundation
import os

@MainActor
protocol LCAppModelDelegate {
    func closeNavigationView()
    func changeAppVisibility(app : LCAppModel)
    func jitLaunch(appName: String, classicMode: UInt) async
    func jitLaunch(withScript script: String, appName: String, classicMode: UInt) async
    func jitLaunch(withPID pid: Int, withScript script: String?, appName: String) async
    func showRunWhenMultitaskAlert() async -> Bool?
}

@MainActor
final class LCAppModel: ObservableObject, Identifiable, Hashable {

    @Published var appInfo : LCAppInfo

    @Published var isAppRunning = false
    @Published var isSigningInProgress = false
    @Published var signProgress = 0.0
    @Published var isExporting = false
    @Published var exportProgress = 0.0
    @Published var metadataRevision: Int = 0
    private var observer : NSKeyValueObservation?

    @Published var uiIsJITNeeded : Bool {
        didSet {
            appInfo.isJITNeeded = uiIsJITNeeded
            LCLaunchCatalogSync.syncFromSharedModel()
        }
    }
    @Published var uiHelperProcessesSupport: Bool {
        didSet {
            appInfo.helperProcessesSupport = uiHelperProcessesSupport
        }
    }
    @Published var uiClassicMode : Bool {
        didSet {
            appInfo.classicMode = uiClassicMode
            LCLaunchCatalogSync.syncFromSharedModel()
        }
    }
    @Published var uiIsHidden : Bool
    @Published var uiIsLocked : Bool
    @Published var uiIsShared : Bool
    @Published var uiDefaultDataFolder : String? {
        didSet {
            LCLaunchCatalogSync.syncFromSharedModel()
        }
    }
    @Published var uiContainers : [LCContainer]
    @Published var uiSelectedContainer : LCContainer?
    @Published var uiIs32bit : Bool
    @Published var uiIs32bitEmulator : Bool
    @Published var uiModuleFolder : String? {
        didSet {
            appInfo.moduleFolder = uiModuleFolder
        }
    }
    @Published var uiDoSymlinkInbox : Bool {
        didSet {
            appInfo.doSymlinkInbox = uiDoSymlinkInbox
        }
    }
    @Published var uiUseLCBundleId : Bool {
        didSet {
            appInfo.doUseLCBundleId = uiUseLCBundleId
        }
    }

    @Published var uiFixFilePickerNew : Bool {
        didSet {
            appInfo.fixFilePickerNew = uiFixFilePickerNew
        }
    }
    @Published var uiFixLocalNotification : Bool {
        didSet {
            appInfo.fixLocalNotification = uiFixLocalNotification
        }
    }
    @Published var uiFixBackgroundTaskIdentifiers : Bool {
        didSet {
            appInfo.fixBackgroundTaskIdentifiers = uiFixBackgroundTaskIdentifiers
        }
    }
    @Published var uiHideLiveContainer : Bool {
        didSet {
            appInfo.hideLiveContainer = uiHideLiveContainer
        }
    }
    @Published var uiModuleLoaderInjectFailed : Bool
    @Published var uiDontInjectModuleLoader : Bool {
        didSet {
            appInfo.dontInjectModuleLoader = uiDontInjectModuleLoader
        }
    }
    @Published var uiDontLoadModuleLoader : Bool {
        didSet {
            appInfo.dontLoadModuleLoader = uiDontLoadModuleLoader
        }
    }
    @Published var uiOrientationLock : LCOrientationLock {
        didSet {
            appInfo.orientationLock = uiOrientationLock
        }
    }
    @Published var uiSelectedLanguage : String {
        didSet {
            appInfo.selectedLanguage = uiSelectedLanguage
        }
    }

    @Published var uiDontSign : Bool {
        didSet {
            appInfo.dontSign = uiDontSign
        }
    }

    @Published var jitLaunchScriptJs: String? {
        didSet {
            appInfo.jitLaunchScriptJs = jitLaunchScriptJs
        }
    }

    @Published var uiSelected32BitEmulator : String {
        didSet {
            appInfo.selected32BitEmulator = uiSelected32BitEmulator
        }
    }

    @Published var uiSpoofSDKVersion : Bool {
        didSet {
            appInfo.spoofSDKVersion = uiSpoofSDKVersion
        }
    }

    @Published var uiRemark : String {
        didSet {
            appInfo.remark = uiRemark
        }
    }

    @Published var uiAutoCleanCacheOnLaunch: Bool {
        didSet {
            appInfo.autoCleanCacheOnLaunch = uiAutoCleanCacheOnLaunch
        }
    }

    @Published var uiDebugModeEnabled: Bool {
        didSet {
            appInfo.debugModeEnabled = uiDebugModeEnabled
        }
    }

    @Published var uiExportModuleSymbolsGlobally: Bool {
        didSet {
            appInfo.exportModuleSymbolsGlobally = uiExportModuleSymbolsGlobally
        }
    }

    @Published var uiIsMultitaskModeSpecificed : MultitaskSpecified {
        didSet {
            appInfo.multitaskSpecified = uiIsMultitaskModeSpecificed;
        }
    }

    public var bundleIdentifier: String {
        get {
            return appInfo.bundleIdentifier() ?? "?"
        }
    }

    public var version: String {
        get {
            return appInfo.version() ?? "?"
        }
    }

    public var displayName: String {
        get {
            return appInfo.displayName() ?? "?"
        }
    }

    public var shouldLaunchInMultitaskMode : Bool {
        get {
            return uiIsMultitaskModeSpecificed == .yes ||
            (uiIsMultitaskModeSpecificed == .default && UserDefaults.standard.bool(forKey: "LCLaunchInMultitaskMode"))
        }
    }

    @Published var supportedLanguages : [String]?

    var delegate : LCAppModelDelegate?

    init(appInfo : LCAppInfo, delegate: LCAppModelDelegate? = nil) {
        self.appInfo = appInfo
        self.delegate = delegate

        if !appInfo.isLocked && appInfo.isHidden {
            appInfo.isLocked = true
        }

        self.uiIsJITNeeded = appInfo.isJITNeeded
        self.uiHelperProcessesSupport = appInfo.helperProcessesSupport
        self.uiClassicMode = appInfo.classicMode
        self.uiIsHidden = appInfo.isHidden
        self.uiIsLocked = appInfo.isLocked
        self.uiIsShared = appInfo.isShared
        self.uiSelectedLanguage = appInfo.selectedLanguage ?? ""
        self.uiDefaultDataFolder = appInfo.dataUUID
        self.uiContainers = appInfo.containers
        self.uiModuleFolder = appInfo.moduleFolder
        self.uiDoSymlinkInbox = appInfo.doSymlinkInbox
        self.uiOrientationLock = appInfo.orientationLock
        self.uiIsMultitaskModeSpecificed = appInfo.multitaskSpecified
        self.uiUseLCBundleId = appInfo.doUseLCBundleId
        self.uiFixFilePickerNew = appInfo.fixFilePickerNew
        self.uiFixLocalNotification = appInfo.fixLocalNotification
        self.uiFixBackgroundTaskIdentifiers = appInfo.fixBackgroundTaskIdentifiers
        self.uiHideLiveContainer = appInfo.hideLiveContainer
        self.uiDontInjectModuleLoader = appInfo.dontInjectModuleLoader
        self.uiModuleLoaderInjectFailed = (appInfo.info()["LCModuleLoaderCantInject"] as? Bool)
            ?? (appInfo.info()["LCTweakLoaderCantInject"] as? Bool)
            ?? false
        self.uiDontLoadModuleLoader = appInfo.dontLoadModuleLoader
        self.uiDontSign = appInfo.dontSign
        self.jitLaunchScriptJs = appInfo.jitLaunchScriptJs
        self.uiSelected32BitEmulator = appInfo.selected32BitEmulator ?? ""
        self.uiSpoofSDKVersion = appInfo.spoofSDKVersion
        self.uiRemark = appInfo.remark ?? ""
        self.uiAutoCleanCacheOnLaunch = appInfo.autoCleanCacheOnLaunch
        self.uiDebugModeEnabled = appInfo.debugModeEnabled
        self.uiExportModuleSymbolsGlobally = appInfo.exportModuleSymbolsGlobally
        self.uiIs32bit = appInfo.is32bit
        self.uiIs32bitEmulator = appInfo.is32bitEmulator
        for container in uiContainers {
            if container.folderName == uiDefaultDataFolder {
                self.uiSelectedContainer = container;
                break
            }
        }
    }

    nonisolated static func == (lhs: LCAppModel, rhs: LCAppModel) -> Bool {
        return lhs === rhs
    }

    nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }

    // You should let LCAppModel.runApp to decide whether to run in multitask mode, but you may override the multitask parameter if necessary
    func runApp(multitask: Bool? = nil, containerFolderName : String? = nil, bundleIdOverride : String? = nil, urlStr : String? = nil, forceJIT: Bool? = nil) async throws{
        if isAppRunning {
            return
        }

        if uiContainers.isEmpty {
            let newName = NSUUID().uuidString
            let newContainer = LCContainer.makeNewContainer(folderName: newName, name: newName, isShared: uiIsShared)
            uiContainers.append(newContainer)
            if uiSelectedContainer == nil {
                uiSelectedContainer = newContainer;
            }
            appInfo.containers = uiContainers;
            newContainer.makeLCContainerInfoPlist(
                appIdentifier: appInfo.bundleIdentifier()!,
                keychainGroupId: LCContainer.allocateKeychainGroupId(excluding: uiContainers)
            )
            appInfo.dataUUID = newName
            uiDefaultDataFolder = newName
        }
        if let containerFolderName {
            uiSelectedContainer = uiContainers.first { $0.folderName == containerFolderName } ?? uiSelectedContainer
        }
        let currentDataFolder = containerFolderName ?? uiSelectedContainer?.folderName

        let jitEnabler = JITEnablerType.resolved(from: LCUtils.appGroupUserDefault)
        var jitNeeded = appInfo.isJITNeeded || appInfo.is32bit || (jitEnabler == .builtIn && appInfo.dontSign)
        if let forceJIT {
            jitNeeded = forceJIT
        }
#if targetEnvironment(simulator)
        jitNeeded = false
#endif

        let classicMode = appInfo.defaultClassicMode
        let explicitMultitask = classicMode == 0 ? (multitask ?? shouldLaunchInMultitaskMode) : false
        let routeToBuiltInLiveProcess = jitNeeded && jitEnabler == .builtIn
        let effectiveMultitask = routeToBuiltInLiveProcess ? true : explicitMultitask

        if MultitaskManager.isMultitasking() || effectiveMultitask,
           let currentDataFolder {
            if await bringExistingMultitaskWindowIfNeeded(dataUUID: currentDataFolder, urlScheme: urlStr) {
                return
            }

        }

        // this is rerouted to bringing app to front, so not needed here?
//        if(MultitaskManager.isUsing(container: uiSelectedContainer!.folderName)) {
//            throw "lc.container.inUse".loc + "\n MultiTask"
//        }

        // if the selected container is in use (either other lc or multitask), open the host lc associated with it
        if
            let fn = uiSelectedContainer?.folderName,
            var runningLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: fn)
        {
            runningLC = (runningLC as NSString).deletingPathExtension

            var openURLComp = URLComponents()
            openURLComp.scheme = runningLC
            if let urlStr {
                openURLComp.host = "open-url"
                openURLComp.queryItems = [
                    URLQueryItem(name: "url", value: Data(urlStr.utf8).base64EncodedString())
                ]
            }
            if let targetURL = openURLComp.url, await UIApplication.shared.open(targetURL) {
                return
            }
        }

        // find a free lc to run non-multitasking shared app. If none, ask user if they want to terminate all multitasking apps
        if MultitaskManager.isMultitasking() && !effectiveMultitask {
            if self.uiIsShared {
                var freeScheme: String? = nil
                LCUtils.forEachInstalledLC(isFree: true) { scheme, shouldBreak in
                    freeScheme = scheme
                    shouldBreak = true
                }
                if let freeScheme {
                    LCUtils.appGroupUserDefault.set(freeScheme, forKey: "LCLaunchExtensionScheme")
                    LCUtils.appGroupUserDefault.set(self.appInfo.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
                    LCUtils.appGroupUserDefault.set(uiSelectedContainer?.folderName, forKey: "LCLaunchExtensionContainerName")
                    if let urlStr {
                        LCUtils.appGroupUserDefault.set(urlStr, forKey: "LCLaunchExtensionLaunchURL")
                    }
                    LCUtils.appGroupUserDefault.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
                    var launchURLComp = URLComponents()
                    launchURLComp.scheme = freeScheme
                    launchURLComp.host = "livecontainer-launch"
                    var queryItems: [URLQueryItem] = []
                    if let bundlePath = self.appInfo.relativeBundlePath {
                        queryItems.append(URLQueryItem(name: "bundle-name", value: bundlePath))
                    }
                    if let folderName = uiSelectedContainer?.folderName {
                        queryItems.append(URLQueryItem(name: "container-folder-name", value: folderName))
                    }

                    launchURLComp.queryItems = queryItems

                    if let url = launchURLComp.url {
                        await UIApplication.shared.open(url)
                    } else {
                        throw "Unable to build URL from launchURLComp???"
                    }
                    return
                }
            }

            guard let ans = await delegate?.showRunWhenMultitaskAlert(), ans else {
                return
            }
        }

        isAppRunning = true
        defer {
            isAppRunning = false
        }
        try await signApp(force: false)

        if let bundleIdOverride {
            UserDefaults.standard.set(bundleIdOverride, forKey: "selected")
        } else {
            UserDefaults.standard.set(self.appInfo.relativeBundlePath, forKey: "selected")
        }
        if let urlStr {
            UserDefaults.standard.setValue(urlStr, forKey: "launchAppUrlScheme")
        }
        UserDefaults.standard.set(uiSelectedContainer?.folderName, forKey: "selectedContainer")

        if jitNeeded {
            if routeToBuiltInLiveProcess {
                let targetBundle = bundleIdOverride ?? self.appInfo.relativeBundlePath ?? ""
                let targetContainer = currentDataFolder ?? uiSelectedContainer?.folderName ?? ""
                let displayName = appInfo.displayName() ?? self.displayName
                // Clear host UserDefaults handoff keys since launchMultitaskGuestApp passes them explicitly.
                UserDefaults.standard.removeObject(forKey: "selected")
                UserDefaults.standard.removeObject(forKey: "selectedContainer")

                // Signal LCBootstrap inside the child LiveProcess to poll checkJITEnabled() up to 15s.
                LCUtils.appGroupUserDefault.set(
                    [
                        "bundle": targetBundle,
                        "container": targetContainer,
                        "waitForJIT": true,
                        "timestamp": Date().timeIntervalSince1970
                    ] as [String: Any],
                    forKey: "LCBuiltInJITWaitRequest"
                )

                let startMaximized = !explicitMultitask || UserDefaults.standard.bool(forKey: "LCLaunchMultitaskMaximized")
                let collapseDock = !explicitMultitask
                    || LCUtils.appGroupUserDefault.bool(forKey: "LCDockStartCollapsed")
                let pid: Int = try await withCheckedThrowingContinuation { continuation in
                    let resumed = OSAllocatedUnfairLock(initialState: false)
                    LCUtils.launchMultitaskGuestApp(
                        targetBundle,
                        displayName: displayName,
                        dataUUID: targetContainer,
                        debugMode: appInfo.debugModeEnabled,
                        startMaximized: startMaximized,
                        collapseDock: collapseDock
                    ) { pidNumber, error in
                        let shouldResume = resumed.withLock { alreadyResumed -> Bool in
                            if alreadyResumed {
                                return false
                            }
                            alreadyResumed = true
                            return true
                        }
                        guard shouldResume else { return }
                        if let error {
                            continuation.resume(throwing: error)
                            return
                        }
                        guard let pidNumber, pidNumber.intValue > 0 else {
                            continuation.resume(throwing: "Failed to obtain PID from LiveProcess")
                            return
                        }
                        continuation.resume(returning: pidNumber.intValue)
                    }
                }

                let scriptData = (self.jitLaunchScriptJs?.isEmpty == false) ? self.jitLaunchScriptJs : nil
                await LCBuiltInJITService.shared.attachToLiveProcessWithScript(
                    pid: pid,
                    bundleID: self.bundleIdentifier,
                    appName: displayName,
                    script: scriptData
                )
                if case .failed(let reason) = LCBuiltInJITService.shared.state {
                    throw reason
                }
            } else if effectiveMultitask {
                let displayName = appInfo.displayName() ?? ""
                let pid: Int = try await withCheckedThrowingContinuation { continuation in
                    let resumed = OSAllocatedUnfairLock(initialState: false)
                    LCUtils.launchMultitaskGuestApp(displayName) { pidNumber, error in
                        let shouldResume = resumed.withLock { alreadyResumed -> Bool in
                            if alreadyResumed {
                                return false
                            }
                            alreadyResumed = true
                            return true
                        }
                        guard shouldResume else { return }
                        if let error {
                            continuation.resume(throwing: error)
                            return
                        }
                        guard let pidNumber, pidNumber.intValue > 0 else {
                            continuation.resume(throwing: "Failed to obtain PID from LiveProcess")
                            return
                        }
                        continuation.resume(returning: pidNumber.intValue)
                    }
                }
                let name = self.appInfo.displayName() ?? ""
                if let scriptData = self.jitLaunchScriptJs, !scriptData.isEmpty {
                    await self.delegate?.jitLaunch(withPID: pid, withScript: scriptData, appName: name)
                } else {
                    await self.delegate?.jitLaunch(withPID: pid, withScript: nil, appName: name)
                }
            } else {
                // Non-multitask JIT flow remains unchanged
                if let scriptData = jitLaunchScriptJs, !scriptData.isEmpty {
                    await delegate?.jitLaunch(withScript: scriptData, appName: self.appInfo.displayName(), classicMode: classicMode)
                } else {
                    await delegate?.jitLaunch(appName: self.appInfo.displayName(), classicMode: classicMode)
                }
            }
        } else if effectiveMultitask {
            try await LCUtils.launchMultitaskGuestApp(appInfo.displayName())
        } else {
            if FileManager.default.fileExists(atPath: "\(appInfo.bundlePath()!)/Frameworks/MetalANGLE.framework/MetalANGLE") {
                let fileContents = "\(appInfo.bundlePath()!)/Frameworks/MetalANGLE.framework/MetalANGLE".data(using: .utf8)
                let fileURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("preloadLibraries.txt")
                try fileContents?.write(to: fileURL)
            }
            LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)
        }

        // Record the launch time
        appInfo.lastLaunched = Date()
    }

    func forceResign() async throws {
        if isAppRunning {
            return
        }
        isAppRunning = true
        defer {
            isAppRunning = false
        }
        try await signApp(force: true)
    }

    func validateCanModifyBundleMetadata() throws {
        if DataManager.shared.model.multiLCStatus == 2 {
            throw "App metadata cannot be edited from a secondary LiveContainer."
        }
        if DataManager.shared.model.activeDebugApp == self {
            throw "Close Debug Studio for \(displayName) before editing metadata."
        }
        if isAppRunning || isSigningInProgress {
            throw "Wait until the app finishes launching or signing before editing metadata."
        }
        for container in uiContainers {
            if MultitaskManager.isUsing(container: container.folderName) {
                throw "Close \(displayName) in Multitask before editing metadata."
            }
            if let runningLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {
                throw "This app is currently running in \(runningLC). Close it before editing metadata."
            }
        }
    }

    func applyCustomMetadata(
        displayName: String,
        bundleName: String,
        bundleIdentifier: String,
        shortVersion: String,
        buildVersion: String,
        minimumOSVersion: String?,
        updateExtensionBundleIds: Bool,
        updateLocalizedNames: Bool,
        resignAfterSave: Bool
    ) async throws {
        try validateCanModifyBundleMetadata()
        let oldBundleId = appInfo.bundleIdentifier() ?? ""
        try appInfo.applyCustomMetadata(
            withDisplayName: displayName,
            bundleName: bundleName,
            bundleIdentifier: bundleIdentifier,
            shortVersion: shortVersion,
            buildVersion: buildVersion,
            minimumOSVersion: minimumOSVersion,
            updateExtensionBundleIds: updateExtensionBundleIds,
            updateLocalizedNames: updateLocalizedNames
        )
        try await finishMetadataMutation(oldBundleId: oldBundleId, resignAfterSave: resignAfterSave)
    }

    func replaceInfoPlist(_ dictionary: [String: Any], resignAfterSave: Bool) async throws {
        try validateCanModifyBundleMetadata()
        let oldBundleId = appInfo.bundleIdentifier() ?? ""
        try appInfo.replaceInfoPlist(with: dictionary)
        try await finishMetadataMutation(oldBundleId: oldBundleId, resignAfterSave: resignAfterSave)
    }

    func resetMetadataToOriginal(resignAfterSave: Bool) async throws {
        try validateCanModifyBundleMetadata()
        let oldBundleId = appInfo.bundleIdentifier() ?? ""
        try appInfo.resetInfoPlistToOriginal()
        try await finishMetadataMutation(oldBundleId: oldBundleId, resignAfterSave: resignAfterSave)
    }

    private func finishMetadataMutation(oldBundleId: String, resignAfterSave: Bool) async throws {
        let newBundleId = appInfo.bundleIdentifier() ?? oldBundleId
        syncContainersAndSharedState(oldBundleId: oldBundleId, newBundleId: newBundleId)
        metadataRevision &+= 1
        objectWillChange.send()

        if resignAfterSave, !uiDontSign, !uiIs32bit {
            try await forceResign()
            metadataRevision &+= 1
            objectWillChange.send()
        }
    }

    private func syncContainersAndSharedState(oldBundleId: String, newBundleId: String) {
        if !newBundleId.isEmpty && newBundleId != oldBundleId {
            for container in uiContainers where container.keychainGroupId >= 0 {
                if container.storageBookMark != nil {
                    guard let resolvedURL = container.resolvedContainerURL,
                          resolvedURL.startAccessingSecurityScopedResource() else {
                        continue
                    }
                    defer { resolvedURL.stopAccessingSecurityScopedResource() }
                    container.makeLCContainerInfoPlist(appIdentifier: newBundleId, keychainGroupId: container.keychainGroupId)
                } else {
                    container.makeLCContainerInfoPlist(appIdentifier: newBundleId, keychainGroupId: container.keychainGroupId)
                }
            }
            if let relPath = appInfo.relativeBundlePath {
                LCAppSortManager.shared.updateBundleIdentifier(
                    oldBundleId: oldBundleId,
                    newBundleId: newBundleId,
                    relativeBundlePath: relPath
                )
            }
        }
        LCAppSortManager.shared.refreshSort()
        AltStoreSourcesViewModel.shared.recomputeAvailableUpdates()

        var guestSchemes = Set<String>()
        for app in DataManager.shared.model.apps {
            if let schemes = app.appInfo.urlSchemes() as? [String] {
                guestSchemes.formUnion(schemes)
            }
        }
        UserDefaults.lcShared().set(Array(guestSchemes), forKey: "LCGuestURLSchemes")
    }

    func signApp(force: Bool = false) async throws {
        var forceSign = force
        // A replaced/rotated signing certificate must re-sign every guest app,
        // even when the old signature still passes F_CHECK_LV within the team.
        if let fingerprint = LCCertificateDiagnostics.currentHostCertificateFingerprint(),
           appInfo.info()["LCSigningCertFingerprint"] as? String != fingerprint {
            forceSign = true
            appInfo.info()["LCSigningCertFingerprint"] = fingerprint
            appInfo.save()
        }
        defer {
            self.observer?.invalidate()
            self.observer = nil
            self.isSigningInProgress = false
        }

        let (signSuccess, signError): (Bool, String?) = await withCheckedContinuation { continuation in
            appInfo.patchExecAndSignIfNeed(completionHandler: { success, error in
                continuation.resume(returning: (success, error))
            }, progressHandler: { [weak self] signProgress in
                Task { @MainActor [weak self] in
                    guard let self else {
                        return
                    }
                    self.isSigningInProgress = true
                    self.observer = signProgress.observe(\.fractionCompleted, options: [.initial, .new]) { [weak self] p, _ in
                        let fraction = p.fractionCompleted
                        Task { @MainActor [weak self] in
                            self?.signProgress = fraction
                        }
                    }
                }
            }, forceSign: forceSign)
        }
        if let signError, !signSuccess {
            throw signError.loc
        }

        // Sign global and per-app modules whenever ModuleLoader injection is enabled
        guard !appInfo.dontInjectModuleLoader else {
            return
        }

        let activeGlobalModulePath = appInfo.isShared ? LCPath.lcGroupModulePath : LCPath.modulePath
        try await LCUtils.signModules(moduleFolderUrl: activeGlobalModulePath, force: forceSign) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isSigningInProgress = true
            }
        }

        if let moduleFolder = appInfo.moduleFolder, !moduleFolder.isEmpty {
            let moduleFolderUrl = activeGlobalModulePath.appendingPathComponent(moduleFolder)
            try await LCUtils.signModules(moduleFolderUrl: moduleFolderUrl, force: forceSign) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isSigningInProgress = true
                }
            }
        }
    }

    func setLocked(newLockState: Bool) async {
        // if locked state in appinfo already match with the new state, we just the change
        if appInfo.isLocked == newLockState {
            return
        }

        if newLockState {
            appInfo.isLocked = true
        } else {
            // authenticate before cancelling locked state
            do {
                let result = try await LCUtils.authenticateUser()
                if !result {
                    uiIsLocked = true
                    return
                }
            } catch {
                uiIsLocked = true
                return
            }

            // auth pass, we need to cancel app's lock and hidden state
            appInfo.isLocked = false
            if appInfo.isHidden {
                await toggleHidden()
            }
        }
        LCLaunchCatalogSync.syncFromSharedModel()
    }

    func toggleHidden() async {
        delegate?.closeNavigationView()
        if appInfo.isHidden {
            appInfo.isHidden = false
            uiIsHidden = false
        } else {
            appInfo.isHidden = true
            uiIsHidden = true
        }
        delegate?.changeAppVisibility(app: self)
        LCLaunchCatalogSync.syncFromSharedModel()
    }

    func loadSupportedLanguages() throws {
        let fm = FileManager.default
        if supportedLanguages != nil {
            return
        }
        supportedLanguages = []
        let fileURLs = try fm.contentsOfDirectory(at: URL(fileURLWithPath: appInfo.bundlePath()!) , includingPropertiesForKeys: nil)
        for fileURL in fileURLs {
            let attributes = try fm.attributesOfItem(atPath: fileURL.path)
            let fileType = attributes[.type] as? FileAttributeType
            if(fileType == .typeDirectory && fileURL.lastPathComponent.hasSuffix(".lproj")) {
                supportedLanguages?.append(fileURL.deletingPathExtension().lastPathComponent)
            }
        }

    }

    private func bringExistingMultitaskWindowIfNeeded(dataUUID: String, urlScheme: String?) async -> Bool {
        if let urlScheme {
            UserDefaults.standard.setValue(urlScheme, forKey: "launchAppUrlScheme")
        }
        var found = MultitaskWindowManager.openExistingAppWindow(dataUUID: dataUUID)
        if !found {
            found = MultitaskDockManager.shared.bringMultitaskViewToFront(uuid: dataUUID)
        }
        if urlScheme != nil, !found {
            UserDefaults.standard.removeObject(forKey: "launchAppUrlScheme")
        }
        return found
    }
    
    static func copy(fromApp: LCAppModel, toAppInfo: LCAppInfo) {
        // copy previous configuration to new app
        toAppInfo.autoSaveDisabled = true
        toAppInfo.isLocked = fromApp.appInfo.isLocked
        toAppInfo.isHidden = fromApp.appInfo.isHidden
        toAppInfo.isShared = fromApp.appInfo.isShared
        
        toAppInfo.containerInfo = fromApp.appInfo.containerInfo
        toAppInfo.moduleFolder = fromApp.appInfo.moduleFolder
        toAppInfo.dataUUID = fromApp.appInfo.dataUUID
        
        toAppInfo.spoofSDKVersion = fromApp.appInfo.spoofSDKVersion
        toAppInfo.doSymlinkInbox = fromApp.appInfo.doSymlinkInbox

        toAppInfo.selectedLanguage = fromApp.appInfo.selectedLanguage

        toAppInfo.orientationLock = fromApp.appInfo.orientationLock
        toAppInfo.dontInjectModuleLoader = fromApp.appInfo.dontInjectModuleLoader
        toAppInfo.hideLiveContainer = fromApp.appInfo.hideLiveContainer
        toAppInfo.dontLoadModuleLoader = fromApp.appInfo.dontLoadModuleLoader
        toAppInfo.dontSign = fromApp.appInfo.dontSign
        toAppInfo.doUseLCBundleId = fromApp.appInfo.doUseLCBundleId
        toAppInfo.fixFilePickerNew = fromApp.appInfo.fixFilePickerNew
        toAppInfo.fixLocalNotification = fromApp.appInfo.fixLocalNotification
        toAppInfo.fixBackgroundTaskIdentifiers = fromApp.appInfo.fixBackgroundTaskIdentifiers
        
        toAppInfo.isJITNeeded = fromApp.appInfo.isJITNeeded
        toAppInfo.jitLaunchScriptJs = fromApp.appInfo.jitLaunchScriptJs
        toAppInfo.helperProcessesSupport = fromApp.appInfo.helperProcessesSupport
        
        toAppInfo.multitaskSpecified = fromApp.appInfo.multitaskSpecified
        toAppInfo.classicMode = fromApp.appInfo.classicMode
        toAppInfo.selected32BitEmulator = fromApp.appInfo.selected32BitEmulator
        toAppInfo.remark = fromApp.appInfo.remark
        toAppInfo.autoCleanCacheOnLaunch = fromApp.appInfo.autoCleanCacheOnLaunch
        toAppInfo.lastAutoCleanDate = fromApp.appInfo.lastAutoCleanDate
        toAppInfo.autoCleanTotalBytesSaved = fromApp.appInfo.autoCleanTotalBytesSaved
        toAppInfo.debugModeEnabled = fromApp.appInfo.debugModeEnabled
        toAppInfo.exportModuleSymbolsGlobally = fromApp.appInfo.exportModuleSymbolsGlobally
        toAppInfo.sourceURL = fromApp.appInfo.sourceURL
        toAppInfo.ignoredUpdateVersion = fromApp.appInfo.ignoredUpdateVersion
        
        toAppInfo.lastLaunched = fromApp.appInfo.lastLaunched
        
        toAppInfo.autoSaveDisabled = false
        toAppInfo.save()
    }
}
