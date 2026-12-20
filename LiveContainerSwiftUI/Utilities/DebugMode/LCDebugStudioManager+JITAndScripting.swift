//
//  LCDebugStudioManager+JITAndScripting.swift
//  LiveContainerSwiftUI
//
//  JIT attachment, JS scripting, network settings/replay, and logging controls.
//

import Foundation
import UIKit

extension LCDebugStudioManager {
    // MARK: - Actions & Introspection API

    func setMacLAN(enabled: Bool) async {
        telemetryStore.isMacLANEnabled = enabled
        UserDefaults.lcShared().set(enabled, forKey: "LCDebugLANEnabled")
        await postAction(["action": "set_lan", "enabled": enabled])
        await refreshStatusOnly()
    }

    func toggleXRay() async {
        await postAction(["action": "toggle_xray"])
        await refreshStatusOnly()
    }

    func toggleTapInspect() async {
        await postAction(["action": "toggle_tap_inspect"])
        await refreshStatusOnly()
    }

    func toggleNotificationMonitor() async {
        await postAction(["action": "toggle_notifications"])
        await refreshStatusOnly()
    }

    func simulateMemoryWarning() async {
        await postAction(["action": "memory_warning"])
    }

    func clearLogs() async {
        consoleStore.clear()
        await postAction(["action": "clear_logs"])
    }

    func clearNetwork(filteredOnly: Bool = false) async {
        if filteredOnly {
            networkStore.clearFilteredOnly()
        } else {
            networkStore.clearAll()
            await postAction(["action": "clear_network"])
        }
    }

    func clearUIEvents() async {
        inspectorStore.clearEvents()
        await postAction(["action": "clear_events"])
    }

    func setNetworkPaused(_ paused: Bool) async {
        telemetryStore.networkPaused = paused
        networkStore.settings.paused = paused
        await postAction(["action": "set_network_paused", "paused": paused])
        await refreshStatusOnly()
    }

    func setNetworkRedactSensitive(_ redact: Bool) async {
        networkStore.settings.redactSensitive = redact
        await postAction([
            "action": "set_network_settings",
            "redactSensitive": redact,
            "redactExports": redact
        ])
        await refreshStatusOnly()
    }

    func loadNetworkSettings() async {
        guard let base = baseURL else { return }
        if let cfg: LCDebugNetworkSettings = await fetchJSON(url: base.appendingPathComponent("api/network/settings")) {
            networkStore.settings = cfg
            telemetryStore.networkPaused = cfg.paused
        }
    }

    func updateNetworkSettings(_ settings: LCDebugNetworkSettings) async {
        networkStore.settings = settings
        telemetryStore.networkPaused = settings.paused
        let dict: [String: Any] = [
            "action": "set_network_settings",
            "paused": settings.paused,
            "cacheMediaBodies": settings.cacheMediaBodies,
            "cacheLimitMB": settings.cacheLimitMB,
            "maxTransactions": settings.maxTransactions,
            "redactSensitive": settings.redactSensitive,
            "redactExports": settings.redactSensitive,
            "excludedHosts": settings.excludedHosts
        ]
        await postAction(dict)
        await loadNetworkSettings()
    }

    func excludeHost(_ host: String) async {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return }
        await postAction(["action": "exclude_host", "host": trimmed])
        await loadNetworkSettings()
    }

    func removeExcludedHost(_ host: String) async {
        await postAction(["action": "remove_excluded_host", "host": host])
        await loadNetworkSettings()
    }

    func clearExcludedHosts() async {
        await postAction(["action": "clear_excluded_hosts"])
        await loadNetworkSettings()
    }

    func fetchNetworkBody(id: String, part: String, redact: Bool) async -> LCDebugNetworkBodyPayload? {
        guard let base = baseURL else { return nil }
        var comp = URLComponents(url: base.appendingPathComponent("api/network/body"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "part", value: part),
            URLQueryItem(name: "redact", value: redact ? "1" : "0")
        ]
        guard let url = comp?.url else { return nil }
        return await fetchJSON(url: url)
    }

    private static func ensureExportsDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LCExports", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func exportHARFileURL(redact: Bool) async -> URL? {
        guard let base = baseURL else { return nil }
        var comp = URLComponents(url: base.appendingPathComponent("api/network/har"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [URLQueryItem(name: "redact", value: redact ? "1" : "0")]
        guard let url = comp?.url else { return nil }
        do {
            let (data, response) = try await session.data(for: authorizedRequest(url: url))
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            let outURL = try Self.ensureExportsDirectory()
                .appendingPathComponent("LiveContainer-Network-\(Int(Date().timeIntervalSince1970)).har")
            try data.write(to: outURL, options: .atomic)
            return outURL
        } catch {
            return nil
        }
    }

    func exportLogsFileURL() -> URL? {
        let content = consoleStore.filteredLogs.map { entry in
            let stamp = LCDebugFormatting.formatTimestamp(entry.timestamp)
            let sub = (entry.subsystem?.isEmpty == false) ? ":\(entry.subsystem!)" : ""
            return "\(stamp.isEmpty ? "" : "[\(stamp)] ")[\(entry.stream.uppercased())\(sub)] \(entry.text)"
        }.joined(separator: "\n")
        guard let data = content.data(using: .utf8) else { return nil }
        do {
            let outURL = try Self.ensureExportsDirectory()
                .appendingPathComponent("LiveContainer-Logs-\(Int(Date().timeIntervalSince1970)).log")
            try data.write(to: outURL, options: .atomic)
            return outURL
        } catch {
            return nil
        }
    }

    func replayTransaction(_ target: LCDebugNetworkReplayTarget) async -> LCDebugNetworkReplayResult {
        guard let base = baseURL else {
            return LCDebugNetworkReplayResult(ok: false, statusCode: nil, durationMs: nil, bytes: nil, error: "Not connected")
        }
        var payload: [String: Any] = [
            "method": target.method,
            "url": target.url,
            "headers": target.headers
        ]
        if let txId = target.transactionId {
            payload["transactionId"] = txId
        }
        if !target.body.isEmpty {
            payload["body"] = target.body
        }
        var req = authorizedRequest(
            url: base.appendingPathComponent("api/network/replay"),
            method: "POST",
            contentType: "application/json"
        )
        req.timeoutInterval = 35
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        do {
            let (data, _) = try await session.data(for: req)
            return try decoder.decode(LCDebugNetworkReplayResult.self, from: data)
        } catch {
            return LCDebugNetworkReplayResult(ok: false, statusCode: nil, durationMs: nil, bytes: nil, error: error.localizedDescription)
        }
    }

    func openReplayComposer(for entry: LCDebugNetworkEntry) {
        Task {
            var initialBody = entry.requestBodyPreview
            if entry.hasRequestBody == true {
                if let full = await fetchNetworkBody(id: entry.id, part: "request", redact: false), !full.text.isEmpty {
                    initialBody = full.text
                }
            }
            networkStore.replayTarget = LCDebugNetworkReplayTarget(
                id: UUID().uuidString,
                transactionId: entry.id,
                method: entry.method,
                url: entry.url,
                headers: entry.requestHeaders,
                body: initialBody
            )
        }
    }

    func evaluateDebugScript(
        source: String,
        persistHooks: Bool = false,
        timeoutSeconds: Double = 5
    ) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let clampedTimeout = min(max(0.5, timeoutSeconds), 30.0)
        let payload: [String: Any] = [
            "source": source,
            "persistHooks": persistHooks,
            "timeoutSeconds": clampedTimeout
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else {
            throw LCDebugClientError.encodingFailed
        }
        var req = authorizedRequest(
            url: base.appendingPathComponent("api/script/eval"),
            method: "POST",
            contentType: "application/json",
            timeout: max(Self.extendedRequestTimeout, clampedTimeout + 10)
        )
        req.httpBody = bodyData
        return try await sendJSONValue(request: req)
    }

    func startDebugScript(source: String, timeoutSeconds: Double = 5) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let clampedTimeout = min(max(0.5, timeoutSeconds), 30.0)
        let payload: [String: Any] = [
            "source": source,
            "timeoutSeconds": clampedTimeout
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else {
            throw LCDebugClientError.encodingFailed
        }
        var req = authorizedRequest(
            url: base.appendingPathComponent("api/script/start"),
            method: "POST",
            contentType: "application/json",
            timeout: max(Self.extendedRequestTimeout, clampedTimeout + 10)
        )
        req.httpBody = bodyData
        return try await sendJSONValue(request: req)
    }

    func listDebugScripts() async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let req = authorizedRequest(
            url: base.appendingPathComponent("api/script"),
            method: "GET",
            timeout: Self.extendedRequestTimeout
        )
        return try await sendJSONValue(request: req)
    }

    func stopDebugScript(id: String? = nil, stopAll: Bool = false) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/script"), resolvingAgainstBaseURL: false)
        var items: [URLQueryItem] = []
        if stopAll {
            items.append(URLQueryItem(name: "all", value: "1"))
        } else if let id, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "id", value: id.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        if !items.isEmpty {
            comp?.queryItems = items
        }
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "DELETE", timeout: Self.extendedRequestTimeout)
        return try await sendJSONValue(request: req)
    }

    // MARK: - JIT Attachment (Child LiveProcess PID)

    private static let strictQueryValueAllowed: CharacterSet = {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-._~")
        return cs
    }()
    private static func encodeQueryValue(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: strictQueryValueAllowed) ?? value
    }

    private static func buildStrictURL(scheme: String, host: String, queryItems: [(String, String)]) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        if !queryItems.isEmpty {
            components.percentEncodedQuery = queryItems
                .map { "\(encodeQueryValue($0.0))=\(encodeQueryValue($0.1))" }
                .joined(separator: "&")
        }
        return components.url
    }

    private func launchEnablerInSecondaryLC(
        schemeToMatch: String,
        innerURL: URL,
        enablerDisplayName: String
    ) async -> Bool {
        let model = DataManager.shared.model
        var candidateLists = [model.apps]
        if model.isHiddenAppUnlocked || !LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding") {
            candidateLists.append(model.hiddenApps)
        }

        var appToLaunch: LCAppModel? = nil
        appLoop:
        for appList in candidateLists {
            for app in appList {
                if let schemes = app.appInfo.urlSchemes() {
                    for scheme in schemes {
                        if let schemeStr = scheme as? String, schemeStr == schemeToMatch {
                            appToLaunch = app
                            break appLoop
                        }
                    }
                }
            }
        }

        guard let appToLaunch else {
            jitStatusBanner = "\(enablerDisplayName) is not installed in LiveContainer."
            return false
        }
        guard appToLaunch.uiIsShared else {
            jitStatusBanner = "\(enablerDisplayName) is installed in LiveContainer, but must be converted to a shared app."
            return false
        }

        var freeScheme = LCSharedUtils.getContainerUsingLCScheme(withFolderName: appToLaunch.uiDefaultDataFolder)
        if freeScheme == nil {
            LCUtils.forEachInstalledLC(isFree: true) { scheme, shouldBreak in
                freeScheme = scheme
                shouldBreak = true
            }
        }
        guard let freeScheme else {
            jitStatusBanner = "No free LiveContainer is available for \(enablerDisplayName). Close another LiveContainer or choose another JIT method."
            return false
        }

        let encodedInner = Data(innerURL.absoluteString.utf8).base64EncodedString()
        guard let launchURL = Self.buildStrictURL(
            scheme: freeScheme,
            host: "open-url",
            queryItems: [("url", encodedInner)]
        ) else {
            jitStatusBanner = "Failed to build \(enablerDisplayName) handoff URL."
            return false
        }

        LCUtils.appGroupUserDefault.set(freeScheme, forKey: "LCLaunchExtensionScheme")
        LCUtils.appGroupUserDefault.set(appToLaunch.appInfo.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
        LCUtils.appGroupUserDefault.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
        await UIApplication.shared.open(launchURL)
        return true
    }

    func attachJIT(for appModel: LCAppModel) async {
        let pid = telemetryStore.pid > 0 ? telemetryStore.pid : Int(expectedPID)
        guard pid > 0 else {
            jitStatusBanner = "Waiting for guest process PID…"
            return
        }

        let groupDefaults = UserDefaults.lcShared() ?? LCUtils.appGroupUserDefault
        let enabler = JITEnablerType.resolved(from: groupDefaults)
        let bundleId = Bundle.main.bundleIdentifier ?? ""
        let rawScript = appModel.jitLaunchScriptJs?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyScript = (rawScript?.isEmpty == false) ? rawScript : nil

        switch enabler {
        case .builtIn:
            jitStatusBanner = "Attaching Built-In JIT to PID \(pid)…"
            await LCBuiltInJITService.shared.attachToLiveProcessWithScript(
                pid: pid,
                bundleID: appModel.bundleIdentifier,
                appName: appModel.displayName,
                script: nonEmptyScript
            )
            switch LCBuiltInJITService.shared.state {
            case .active(let activePID, _, _, let mode):
                jitStatusBanner = "Built-In JIT active on PID \(activePID) (\(mode))."
            case .failed(let reason):
                jitStatusBanner = "Built-In JIT failed: \(reason)"
            case .idle:
                jitStatusBanner = "Built-In JIT enabled on PID \(pid)."
            case .connecting(let msg), .attaching(let msg):
                jitStatusBanner = msg
            }

        case .StosDebug, .StosDebugLC:
            var queryItems: [(String, String)] = [
                ("bundleId", bundleId),
                ("appName", appModel.displayName),
                ("pid", String(pid))
            ]
            if enabler == .StosDebugLC {
                queryItems.append(("relaunchApp", "false"))
            }
            queryItems.append(("forcePID", "true"))
            if let script = nonEmptyScript {
                queryItems.append(("script", script))
            }
            guard let url = Self.buildStrictURL(scheme: "stosdebug", host: "enableJIT", queryItems: queryItems) else {
                jitStatusBanner = "Failed to build StosDebug URL for PID \(pid)."
                return
            }
            if enabler == .StosDebugLC {
                if await launchEnablerInSecondaryLC(schemeToMatch: "stosdebug", innerURL: url, enablerDisplayName: "StosDebug") {
                    jitStatusBanner = "Requested JIT via StosDebug (LiveContainer) for PID \(pid)."
                }
            } else {
                await UIApplication.shared.open(url)
                jitStatusBanner = "Requested JIT via StosDebug for PID \(pid)."
            }

        case .StikJIT, .StikJITLC:
            var queryItems: [(String, String)] = [
                ("bundle-id", bundleId),
                ("pid", String(pid))
            ]
            if let script = nonEmptyScript {
                queryItems.append(("script-data", script))
            }
            guard let url = Self.buildStrictURL(scheme: "stikjit", host: "enable-jit", queryItems: queryItems) else {
                jitStatusBanner = "Failed to build StikDebug URL for PID \(pid)."
                return
            }
            if enabler == .StikJITLC {
                if await launchEnablerInSecondaryLC(schemeToMatch: "stikjit", innerURL: url, enablerDisplayName: "StikDebug") {
                    jitStatusBanner = "Requested JIT via StikDebug (LiveContainer) for PID \(pid)."
                }
            } else {
                await UIApplication.shared.open(url)
                jitStatusBanner = "Requested JIT via StikDebug for PID \(pid)."
            }

        case .SideStore:
            guard let url = Self.buildStrictURL(
                scheme: "sidestore",
                host: "enable-jit",
                queryItems: [
                    ("bundle-id", bundleId),
                    ("pid", String(pid))
                ]
            ) else {
                jitStatusBanner = "Failed to build SideStore URL for PID \(pid)."
                return
            }
            await UIApplication.shared.open(url)
            jitStatusBanner = "Requested JIT via SideStore for PID \(pid)."

        case .SideJITServer:
            let serverAddress = (groupDefaults.string(forKey: "LCSideJITServerAddress") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let deviceUDID = (groupDefaults.string(forKey: "LCDeviceUDID") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !serverAddress.isEmpty, !deviceUDID.isEmpty,
                  var components = URLComponents(string: serverAddress) else {
                jitStatusBanner = "Configure SideJITServer address and Device UDID in Settings first."
                return
            }
            let rawBasePath = components.percentEncodedPath
            let basePath = rawBasePath.hasSuffix("/") ? String(rawBasePath.dropLast()) : rawBasePath
            let encodedUDID = Self.encodeQueryValue(deviceUDID)
            let encodedBundle = Self.encodeQueryValue(bundleId)
            components.percentEncodedPath = "\(basePath)/\(encodedUDID)/\(encodedBundle)"
            components.percentEncodedQuery = "pid=\(Self.encodeQueryValue(String(pid)))"
            guard let targetURL = components.url else {
                jitStatusBanner = "Failed to construct SideJITServer URL."
                return
            }
            jitStatusBanner = "Contacting SideJITServer for PID \(pid)…"
            do {
                let (data, _) = try await URLSession.shared.data(for: URLRequest(url: targetURL))
                let reply = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                jitStatusBanner = reply.isEmpty ? "SideJITServer responded for PID \(pid)." : reply
            } catch {
                jitStatusBanner = "Failed to contact SideJITServer: \(error.localizedDescription)"
            }

        case .JITStreamerEBLegacy:
            jitStatusBanner = "JitStreamer-EB Legacy only supports relaunch JIT. Switch to Built-In JIT, StikDebug, StosDebug, SideStore, or SideJITServer to attach to live PID \(pid)."
        }
    }

}
