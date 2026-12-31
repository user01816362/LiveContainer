//
//  LCAppListView+ActionsAndImport.swift
//  LiveContainerSwiftUI
//

import SwiftUI
import UIKit

extension LCAppListView {
    func onOpenWebViewTapped() async {
        guard let urlToOpen = await webViewUrlInput.open(), urlToOpen != "" else {
            return
        }
        await openWebView(urlString: urlToOpen)
        
    }

    func onAppear() {
        sharedModel.appModelDelegate = self
        for app in sharedModel.apps {
            app.delegate = self
        }
        for app in sharedModel.hiddenApps {
            app.delegate = self
        }
        Task {
            await autoCleanEnabledAppsOnStartup()
        }
        didAppear = true
    }

    private func shouldAutoClean(_ app: LCAppModel) -> Bool {
        guard app.uiAutoCleanCacheOnLaunch else { return false }
        // Skip apps with any actively running container.
        let isRunning = app.uiContainers.contains { container in
            MultitaskManager.isUsing(container: container.folderName)
                || LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) != nil
        }
        if isRunning {
            return false
        }
        // Skip apps that have not been launched since the previous auto-clean.
        if let lastClean = app.appInfo.lastAutoCleanDate {
            guard let lastLaunched = app.appInfo.lastLaunched, lastLaunched > lastClean else {
                return false
            }
        }
        return true
    }

    private func performAutoCleanIfNeeded(for app: LCAppModel) async {
        guard shouldAutoClean(app) else { return }
        let summary = await LCCacheCleaner.cleanApp(app, includeIconCache: false)
        if summary.skippedRunningContainers.isEmpty || summary.itemsRemoved > 0 {
            app.appInfo.recordAutoClean(withBytesSaved: summary.bytesFreed)
        }
        app.objectWillChange.send()
    }

    func autoCleanEnabledAppsOnStartup() async {
        if didRunAutoCleanOnStartup {
            return
        }
        didRunAutoCleanOnStartup = true

        let appsToConsider = sharedModel.apps + sharedModel.hiddenApps
        for app in appsToConsider {
            await performAutoCleanIfNeeded(for: app)
        }
    }
    
    func openWebView(urlString: String) async {
        guard var urlToOpen = URLComponents(string: urlString), urlToOpen.url != nil else {
            errorInfo = "lc.appList.urlInvalidError".loc
            errorShow = true
            return
        }
        if urlToOpen.scheme == nil || urlToOpen.scheme! == "" {
            urlToOpen.scheme = "https"
        }
        
        if urlToOpen.scheme?.lowercased() == "itms-services" {
            await installFromPlist(urlStr: urlString)
            return
        }
        
        if urlToOpen.scheme != "https" && urlToOpen.scheme != "http" {
            var appToLaunch : LCAppModel? = nil
            var appListsToConsider = [sharedModel.apps]
            if sharedModel.isHiddenAppUnlocked || !LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding") {
                appListsToConsider.append(sharedModel.hiddenApps)
            }
            appLoop:
            for appList in appListsToConsider {
                for app in appList {
                    if let schemes = app.appInfo.urlSchemes() {
                        for scheme in schemes {
                            if let scheme = scheme as? String, scheme == urlToOpen.scheme {
                                appToLaunch = app
                                break appLoop
                            }
                        }
                    }
                }
            }


            guard let appToLaunch = appToLaunch else {
                errorInfo = "lc.appList.schemeCannotOpenError %@".localizeWithFormat(urlToOpen.scheme!)
                errorShow = true
                return
            }
            
            if appToLaunch.appInfo.isLocked && !sharedModel.isHiddenAppUnlocked {
                do {
                    if !(try await LCUtils.authenticateUser()) {
                        return
                    }
                } catch {
                    errorInfo = error.localizedDescription
                    errorShow = true
                    return
                }
            }
            
            await performAutoCleanIfNeeded(for: appToLaunch)
            
            do {
                try await appToLaunch.runApp(urlStr: urlToOpen.url!.absoluteString)
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
            }
            
            return
        }
        webViewURL = urlToOpen.url!
        if webViewOpened {
            webViewOpened = false
            try? await Task.sleep(for: .milliseconds(100))
        }
        webViewOpened = true
    }

    func startInstallApp(
        _ fileUrl: URL,
        forceEdit: Bool = false,
        deleteSourceOnFinish: Bool = true
    ) async {
        let displayName = fileUrl.deletingPathExtension().lastPathComponent
        downloadManager.enqueueLocalIPAInstall(
            url: fileUrl,
            displayName: displayName.isEmpty ? fileUrl.lastPathComponent : displayName,
            deleteSourceOnFinish: deleteSourceOnFinish,
            forceEdit: forceEdit,
            chooseAppToReplace: { @MainActor options in
                self.installOptions = options
                return await self.installReplaceAlert.open()
            }
        )
    }

    func startInstallFromUrl() async {
        guard let installUrlStr = await installUrlInput.open(), installUrlStr.count > 0 else {
            return
        }
        if let url = URL(string: installUrlStr), url.scheme?.lowercased() == "itms-services" {
            await installFromPlist(urlStr: installUrlStr)
            return
        }
        await installFromUrl(urlStr: installUrlStr)
    }

    private func isAllowedRemoteScheme(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    func installFromPlist(urlStr: String) async {
        if isFetchingManifest {
            return
        }

        if sharedModel.multiLCStatus == 2 {
            errorInfo = "lc.appList.manageInPrimaryTip".loc
            errorShow = true
            return
        }

        var plistUrlStr = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)

        if plistUrlStr.lowercased().hasPrefix("itms-services://") {
            if let urlComponents = URLComponents(string: plistUrlStr),
               let queryItems = urlComponents.queryItems,
               let urlParam = queryItems.first(where: { $0.name == "url" })?.value {
                plistUrlStr = urlParam
            } else {
                errorInfo = "lc.appList.plistInvalidError".loc
                errorShow = true
                return
            }
        }

        guard let plistUrl = URL(string: plistUrlStr), isAllowedRemoteScheme(plistUrl) else {
            errorInfo = "lc.appList.urlInvalidError".loc
            errorShow = true
            return
        }

        isFetchingManifest = true
        defer { isFetchingManifest = false }

        do {
            let maxManifestBytes = 2 * 1024 * 1024
            var request = URLRequest(url: plistUrl)
            request.timeoutInterval = 30
            let (asyncBytes, response) = try await URLSession.shared.bytes(for: request)

            if let httpResponse = response as? HTTPURLResponse,
               !(200...299).contains(httpResponse.statusCode) {
                errorInfo = "HTTP \(httpResponse.statusCode)"
                errorShow = true
                return
            }

            if response.expectedContentLength > Int64(maxManifestBytes) {
                errorInfo = "Manifest plist exceeds maximum allowed size (2 MB)."
                errorShow = true
                return
            }

            var data = Data()
            data.reserveCapacity(min(max(Int(response.expectedContentLength), 4096), maxManifestBytes))
            for try await byte in asyncBytes {
                if data.count >= maxManifestBytes {
                    errorInfo = "Manifest plist exceeds maximum allowed size (2 MB)."
                    errorShow = true
                    return
                }
                data.append(byte)
            }

            guard let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let items = plist["items"] as? [[String: Any]],
                  let firstItem = items.first,
                  let assets = firstItem["assets"] as? [[String: Any]] else {
                errorInfo = "lc.appList.plistParseError".loc
                errorShow = true
                return
            }

            var ipaUrlStr: String?
            for asset in assets {
                if let kind = asset["kind"] as? String, kind == "software-package",
                   let url = asset["url"] as? String {
                    ipaUrlStr = url
                    break
                }
            }

            guard let ipaUrlStr,
                  let ipaUrl = URL(string: ipaUrlStr.trimmingCharacters(in: .whitespacesAndNewlines)),
                  isAllowedRemoteScheme(ipaUrl) else {
                errorInfo = ipaUrlStr == nil ? "lc.appList.plistNoIpaError".loc : "lc.appList.urlInvalidError".loc
                errorShow = true
                return
            }

            let metadata = firstItem["metadata"] as? [String: Any]
            let metadataTitle = (metadata?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let metadataVersion = (metadata?["bundle-version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let metadataBundleId = (metadata?["bundle-identifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

            let fallbackName = ipaUrl.deletingPathExtension().lastPathComponent
            let baseName = (metadataTitle?.isEmpty == false) ? metadataTitle! : (fallbackName.isEmpty ? ipaUrl.lastPathComponent : fallbackName)
            let displayName: String
            if let metadataVersion, !metadataVersion.isEmpty {
                displayName = "\(baseName) \(metadataVersion)"
            } else {
                displayName = baseName
            }

            downloadManager.enqueueAppDownload(
                url: ipaUrl,
                displayName: displayName,
                version: (metadataVersion?.isEmpty == false) ? metadataVersion : nil,
                targetAppBundleId: (metadataBundleId?.isEmpty == false) ? metadataBundleId : nil
            )
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    func installFromUrl(urlStr: String) async {
        if sharedModel.multiLCStatus == 2 {
            errorInfo = "lc.appList.manageInPrimaryTip".loc
            errorShow = true
            return
        }

        let trimmed = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var installUrl = URL(string: trimmed) else {
            errorInfo = "lc.appList.urlInvalidError".loc
            errorShow = true
            return
        }

        if installUrl.scheme?.lowercased() == "itms-services" {
            await installFromPlist(urlStr: trimmed)
            return
        }

        if installUrl.isFileURL {
            let fileExtension = installUrl.pathExtension.lowercased()
            if fileExtension != "ipa" && fileExtension != "tipa" {
                errorInfo = "lc.appList.urlFileIsNotIpaError".loc
                errorShow = true
                return
            }

            let fm = FileManager.default
            var didStartAccessing = false
            if !fm.isReadableFile(atPath: installUrl.path),
               let bookmarkData = LCUtils.appGroupUserDefault.data(forKey: "LCLaunchExtensionFileBookmark") {
                do {
                    var isStale = false
                    let resolvedURL = try URL(
                        resolvingBookmarkData: bookmarkData,
                        options: URL.BookmarkResolutionOptions(rawValue: 1 << 10),
                        relativeTo: nil,
                        bookmarkDataIsStale: &isStale
                    )
                    installUrl = resolvedURL
                    didStartAccessing = resolvedURL.startAccessingSecurityScopedResource()
                } catch {
                    errorInfo = "Failed to resolve shared IPA bookmark: \(error.localizedDescription)"
                    errorShow = true
                    return
                }
            }

            if !fm.isReadableFile(atPath: installUrl.path) && !didStartAccessing {
                didStartAccessing = installUrl.startAccessingSecurityScopedResource()
            }

            if !fm.isReadableFile(atPath: installUrl.path) && !didStartAccessing {
                errorInfo = "lc.appList.ipaAccessError".loc
                errorShow = true
                return
            }

            defer {
                if didStartAccessing {
                    installUrl.stopAccessingSecurityScopedResource()
                }
            }

            var shouldDelete = false
            if let documentsDirectory = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
                let inboxURL = documentsDirectory.appendingPathComponent("Inbox")
                shouldDelete = installUrl.deletingLastPathComponent().standardizedFileURL == inboxURL.standardizedFileURL
            }

            let originalName = installUrl.deletingPathExtension().lastPathComponent
            let sourceURLForImport = installUrl
            let moveInsteadOfCopy = shouldDelete

            // Relocate/copy into a sandbox-owned temporary file while security-scoped access is active,
            // then hand off asynchronously to LCDownloadManager.
            let stagedImportURL = fm.temporaryDirectory.appendingPathComponent("LCInstall-\(UUID().uuidString).\(fileExtension)")
            do {
                try await lcRunOffMain {
                    let localFM = FileManager.default
                    if localFM.fileExists(atPath: stagedImportURL.path) {
                        try localFM.removeItem(at: stagedImportURL)
                    }
                    if moveInsteadOfCopy {
                        try localFM.moveItem(at: sourceURLForImport, to: stagedImportURL)
                    } else {
                        try localFM.copyItem(at: sourceURLForImport, to: stagedImportURL)
                    }
                }
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
                return
            }

            downloadManager.enqueueLocalIPAInstall(
                url: stagedImportURL,
                displayName: originalName.isEmpty ? sourceURLForImport.lastPathComponent : originalName,
                deleteSourceOnFinish: true,
                forceEdit: false,
                chooseAppToReplace: { @MainActor options in
                    self.installOptions = options
                    return await self.installReplaceAlert.open()
                }
            )
            return
        }

        guard isAllowedRemoteScheme(installUrl) else {
            errorInfo = "lc.appList.urlInvalidError".loc
            errorShow = true
            return
        }

        downloadManager.enqueueAppDownload(
            url: installUrl,
            displayName: installUrl.deletingPathExtension().lastPathComponent
        )
    }
    
    func removeApp(app: LCAppModel) {
        sharedModel.apps.removeAll { now in
            return app == now
        }
        sharedModel.hiddenApps.removeAll { now in
            return app == now
        }
    }
    
    func changeAppVisibility(app: LCAppModel) {
        let schemes = (app.appInfo.urlSchemes() as? [Any]) ?? []
        if app.appInfo.isHidden {
            sharedModel.apps.removeAll { now in
                return app == now
            }
            if !sharedModel.hiddenApps.contains(app) {
                sharedModel.hiddenApps.append(app)
            }
            if !schemes.isEmpty {
                UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes")
                    .removeObjects(in: schemes)
            }
        } else {
            sharedModel.hiddenApps.removeAll { now in
                return app == now
            }
            if !sharedModel.apps.contains(app) {
                sharedModel.apps.append(app)
            }
            if !schemes.isEmpty {
                UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes")
                    .addObjects(from: schemes)
            }
        }
    }
    
    func launchAppWithBundleId(bundleId : String, container : String?, urlStr: String? = nil, forceJIT: Bool? = nil) async {
        if bundleId == "" {
            return
        }
        var appFound : LCAppModel? = nil
        var isFoundAppLocked = false
        for app in sharedModel.apps {
            if app.appInfo.relativeBundlePath == bundleId {
                appFound = app
                if app.appInfo.isLocked {
                    isFoundAppLocked = true
                }
                break
            }
        }
        if appFound == nil && !LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding") {
            for app in sharedModel.hiddenApps {
                if app.appInfo.relativeBundlePath == bundleId {
                    appFound = app
                    isFoundAppLocked = true
                    break
                }
            }
        }
        
        if appFound == nil && bundleId == "builtinSideStore" {
            appFound = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared)
        }
        
        if isFoundAppLocked && !sharedModel.isHiddenAppUnlocked {
            do {
                let result = try await LCUtils.authenticateUser()
                if !result {
                    return
                }
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
                return
            }
        }
        
        guard let appFound else {
            errorInfo = "lc.appList.appNotFoundError".loc
            errorShow = true
            return
        }

        await performAutoCleanIfNeeded(for: appFound)

        do {
            try await appFound.runApp(multitask: nil, containerFolderName: container, urlStr: urlStr, forceJIT: forceJIT)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
        
    }
    
    func authenticateUser() async {
        do {
            if !(try await LCUtils.authenticateUser()) {
                return
            }
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            return
        }
    }
    
    func jitLaunch(appName: String, classicMode: UInt) async {
        await jitLaunch(withScript: "", appName: appName, classicMode: classicMode)
    }

    func jitLaunch(withScript script: String, appName: String, classicMode: UInt) async {
        await MainActor.run {
            jitLog = ""
        }
        let enableJITTask = Task {
            let didEnable = await LCUtils.askForJIT(withScript: script, appName: appName, classicMode: classicMode) { newMsg in
                self.jitLog += "\(newMsg)\n"
            }
            let jitEnabler = JITEnablerType.resolved(from: LCUtils.appGroupUserDefault)
            if didEnable && jitEnabler == .builtIn {
                self.jitAlert.close(result: true)
            }
        }
        guard let result = await jitAlert.open(), result else {
            UserDefaults.standard.removeObject(forKey: "selected")
            enableJITTask.cancel()
            return
        }
        LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)

    }
    
    func jitLaunch(withPID pid: Int, withScript script: String? = nil, appName: String) async {
        let jitEnabler = JITEnablerType.resolved(from: LCUtils.appGroupUserDefault)
        if jitEnabler == .builtIn {
            let hostBundleID = Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer"
            await LCBuiltInJITService.shared.attachToLiveProcessWithScript(
                pid: pid,
                bundleID: hostBundleID,
                appName: appName,
                script: script
            )
            if let jitError = LCBuiltInJITService.shared.lastError, !jitError.isEmpty {
                errorInfo = jitError
                errorShow = true
            }
            return
        }

        await MainActor.run {
            let encodedData = script?.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)

            if jitEnabler == .StosDebug || jitEnabler == .StosDebugLC {
                let encoded = encodedData.map { "&script=\($0)" } ?? ""
                if jitEnabler == .StosDebugLC {
                    if sharedModel.apps.contains(where: { app in
                        app.appInfo.urlSchemes().contains("stosdebug") &&
                        (sharedModel.multiLCStatus != 2 || app.appInfo.isShared)
                    }) {
                        let safeAppName = appName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? appName
                        if let url = URL(string: "stosdebug://enableJIT?bundleId=\(Bundle.main.bundleIdentifier!)&appName=\(safeAppName)&pid=\(pid)&relaunchApp=false&forcePID=true\(encoded)") {
                            Task { await openWebView(urlString: url.absoluteString) }
                        }
                    } else {
                        errorInfo = "StosDebug is not found. Please install it first and switch it to shared app."
                        errorShow = true
                        return
                    }
                } else {
                    let safeAppName = appName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? appName
                    if let url = URL(string: "stosdebug://enableJIT?bundleId=\(Bundle.main.bundleIdentifier!)&appName=\(safeAppName)&pid=\(pid)&forcePID=true\(encoded)") {
                        UIApplication.shared.open(url)
                    }
                }
                return
            }

            let encoded = encodedData.map { "&script-data=\($0)" } ?? ""
            if let url = URL(string: "stikjit://enable-jit?bundle-id=\(Bundle.main.bundleIdentifier!)&pid=\(pid)\(encoded)") {
                if jitEnabler == .StikJITLC {
                    if sharedModel.apps.contains(where: { app in
                        app.appInfo.urlSchemes().contains("stikjit") &&
                        (sharedModel.multiLCStatus != 2 || app.appInfo.isShared)
                    }) {
                        Task { await openWebView(urlString: url.absoluteString) }
                    } else {
                        errorInfo = "StikDebug is not found. Please install it first and switch it to shared app."
                        errorShow = true
                        return
                    }
                } else {
                    UIApplication.shared.open(url)
                }
            }
        }
    }

    func showRunWhenMultitaskAlert() async -> Bool? {
        return await runWhenMultitaskAlert.open()
    }
    
    func installMdm(data: Data) {
        safariViewURL = URL(string:"data:application/x-apple-aspen-config;base64,\(data.base64EncodedString())")!
        safariViewOpened = true
    }
    
    func openNavigationView(view: AnyView) {
        navigateTo = view
        isNavigationActive = true
    }
    
    func promptForGeneratedIconStyle() async -> GeneratedIconStyle? {
        return await generatedIconStyleSelector.open()
    }
    
    func closeNavigationView() {
        isNavigationActive = false
        navigateTo = nil
    }
    
    func copyError() {
        UIPasteboard.general.string = errorInfo
    }
    
    func handleURL(url : URL) {
        if url.isFileURL {
            Task { await installFromUrl(urlStr: url.absoluteString) }
            return
        }
        
        if url.scheme == "sidestore" && UserDefaults.sideStoreExist() {
            UserDefaults.standard.setValue(url.absoluteString, forKey: "launchAppUrlScheme")
            LCUtils.openSideStoreWithLoopbackCheck(delegate: self, urlStr: url.absoluteString)
            return
        }
        
        if url.host == "open-web-page" || url.host == "open-url" {
            if let urlComponent = URLComponents(url: url, resolvingAgainstBaseURL: false), let queryItem = urlComponent.queryItems?.first {
                if queryItem.value?.isEmpty ?? true {
                    return
                }
                
                if let decodedData = Data(base64Encoded: queryItem.value ?? ""),
                   let decodedUrl = String(data: decodedData, encoding: .utf8) {
                    Task { await openWebView(urlString: decodedUrl) }
                }
            }
        } else if url.host == "livecontainer-launch" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                var bundleId : String? = nil
                var containerName : String? = nil
                var forceJIT: Bool? = nil
                var urlStr: String? = nil
                for queryItem in components.queryItems ?? [] {
                    if queryItem.name == "bundle-name", let bundleId1 = queryItem.value {
                        bundleId = bundleId1
                    } else if queryItem.name == "container-folder-name", let containerName1 = queryItem.value {
                        containerName = containerName1
                    } else if queryItem.name == "jit", let forceJIT1 = queryItem.value {
                        if forceJIT1 == "true" {
                            forceJIT = true
                        } else if forceJIT1 == "false" {
                            forceJIT = false
                        }
                    } else if queryItem.name == "open-url" {
                        if let decodedData = Data(base64Encoded: queryItem.value ?? ""),
                           let decodedUrl = String(data: decodedData, encoding: .utf8) {
                            urlStr = decodedUrl
                        }
                    }
                }
                if let bundleId, bundleId != "ui"{
                    Task { await launchAppWithBundleId(bundleId: bundleId, container: containerName, urlStr: urlStr, forceJIT: forceJIT) }
                }
            }
        } else if url.host == "install" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                var installUrl : String? = nil
                for queryItem in components.queryItems ?? [] {
                    if queryItem.name == "url", let installUrl1 = queryItem.value {
                        installUrl = installUrl1
                    }
                }
                if let installUrl {
                    Task { await installFromUrl(urlStr: installUrl) }
                }
            }
        }
    }
}
