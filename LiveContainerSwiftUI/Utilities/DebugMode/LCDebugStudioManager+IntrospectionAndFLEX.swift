//
//  LCDebugStudioManager+IntrospectionAndFLEX.swift
//  LiveContainerSwiftUI
//
//  FLEX runtime, heap, database, filesystem, trace, memory-peek, and UI introspection RPCs.
//

import Foundation

private struct LCDebugDriveRequestPayload: Encodable, Sendable {
    let steps: [LCDebugDriveStep]
}


extension LCDebugStudioManager {
    func loadEvents() async {
        guard let base = baseURL else { return }
        if let list: [LCDebugUIEventEntry] = await fetchJSON(url: base.appendingPathComponent("api/events")) {
            inspectorStore.replaceEvents(list)
        }
    }

    func loadHierarchy() async {
        guard let base = baseURL else { return }
        inspectorStore.isLoadingHierarchy = true
        defer { inspectorStore.isLoadingHierarchy = false }
        do {
            let (data, _) = try await session.data(for: authorizedRequest(url: base.appendingPathComponent("api/hierarchy")))
            let parsed = await Task.detached(priority: .userInitiated) {
                LCDebugFormatting.parseHierarchyWindows(from: data)
            }.value
            inspectorStore.hierarchyWindows = parsed.windows
            inspectorStore.hierarchyText = parsed.prettyJSON
        } catch {
            inspectorStore.hierarchyText = "Failed to capture view hierarchy: \(error.localizedDescription)"
        }
    }

    func loadDylibs() async {
        guard let base = baseURL else { return }
        if let list: [LCDebugDylibEntry] = await fetchJSON(url: base.appendingPathComponent("api/dylibs")) {
            inspectorStore.dylibs = list
        }
    }

    func fetchDylibsRich() async throws -> [LCDebugDylibRichEntry] {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let req = authorizedRequest(url: base.appendingPathComponent("api/dylibs"), method: "GET")
        return try await sendAndDecode(request: req, as: [LCDebugDylibRichEntry].self)
    }

    @discardableResult
    func searchObjCClasses(query: String, image: String? = nil, limit: Int? = nil) async -> [String] {
        guard let base = baseURL else { return [] }
        var comp = URLComponents(url: base.appendingPathComponent("api/classes"), resolvingAgainstBaseURL: false)
        var items: [URLQueryItem] = [URLQueryItem(name: "q", value: query)]
        if let image, !image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "image", value: image))
        }
        if let limit, limit > 0 {
            items.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        comp?.queryItems = items
        guard let url = comp?.url else { return [] }
        if let matches: [String] = await fetchJSON(url: url) {
            inspectorStore.objcClasses = matches
            return matches
        }
        return []
    }

    @discardableResult
    func inspectObjCClass(_ className: String) async -> LCDebugClassDetail? {
        guard let base = baseURL else { return nil }
        var comp = URLComponents(url: base.appendingPathComponent("api/classes"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [URLQueryItem(name: "class", value: className)]
        guard let url = comp?.url else { return nil }
        if let detail: LCDebugClassDetail = await fetchJSON(url: url) {
            inspectorStore.selectedClassDetail = detail
            return detail
        }
        return nil
    }

    func fetchObjCClassDetailRich(_ className: String) async throws -> LCDebugRichClassDetail {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/classes"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [URLQueryItem(name: "class", value: className)]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET")
        return try await sendAndDecode(request: req, as: LCDebugRichClassDetail.self)
    }

    func loadSandbox() async {
        guard let base = baseURL else { return }
        if let summary: LCDebugSandboxSummary = await fetchJSON(url: base.appendingPathComponent("api/sandbox")) {
            inspectorStore.sandboxSummary = summary
        }
    }

    func loadFridaInfo() async {
        guard let base = baseURL else { return }
        if let info: LCDebugFridaInfo = await fetchJSON(url: base.appendingPathComponent("api/frida")) {
            inspectorStore.fridaInfo = info
        }
    }

    // MARK: - Runtime Diagnostics, JIT-Less Method Tracer & Memory Peek API

    func fetchRuntimeDiagnostics(redact: Bool = true) async throws -> LCDebugRuntimeDiagnostics {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/runtime/diagnostics"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [URLQueryItem(name: "redact", value: redact ? "1" : "0")]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        var req = authorizedRequest(url: url, method: "GET")
        req.timeoutInterval = 20
        return try await sendAndDecode(request: req, as: LCDebugRuntimeDiagnostics.self)
    }

    func startMethodTrace(className: String, selectorName: String) async throws -> LCDebugTraceMutationResult {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let payload: [String: String] = [
            "class": className,
            "selector": selectorName
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else {
            throw LCDebugClientError.encodingFailed
        }
        var req = authorizedRequest(
            url: base.appendingPathComponent("api/trace"),
            method: "POST",
            contentType: "application/json"
        )
        req.httpBody = bodyData
        return try await sendAndDecodeAllowing400(request: req, as: LCDebugTraceMutationResult.self)
    }

    func stopMethodTrace(className: String? = nil, selectorName: String? = nil) async throws -> LCDebugTraceMutationResult {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/trace"), resolvingAgainstBaseURL: false)
        var items: [URLQueryItem] = []
        if let className, !className.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "class", value: className))
        }
        if let selectorName, !selectorName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "selector", value: selectorName))
        }
        if !items.isEmpty {
            comp?.queryItems = items
        }
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "DELETE")
        return try await sendAndDecodeAllowing400(request: req, as: LCDebugTraceMutationResult.self)
    }

    func fetchTraceSnapshot() async throws -> LCDebugTraceSnapshot {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let req = authorizedRequest(url: base.appendingPathComponent("api/trace"), method: "GET")
        let snapshot = try await sendAndDecode(request: req, as: LCDebugTraceSnapshot.self)
        if let events = snapshot.events {
            inspectorStore.replaceTraceEvents(events)
        }
        return snapshot
    }

    func peekMemory(
        address: String? = nil,
        image: String? = nil,
        unslidOffset: String? = nil,
        length: Int = 64
    ) async throws -> LCDebugMemoryPeekResult {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/mempeek"), resolvingAgainstBaseURL: false)
        var items: [URLQueryItem] = []
        if let address, !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "addr", value: address))
        }
        if let image, !image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "image", value: image))
        }
        if let unslidOffset, !unslidOffset.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "unslid_offset", value: unslidOffset))
        }
        let clampedLen = min(max(1, length), 4096)
        items.append(URLQueryItem(name: "length", value: String(clampedLen)))
        comp?.queryItems = items
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET")
        return try await sendAndDecodeAllowing400(request: req, as: LCDebugMemoryPeekResult.self)
    }

    // MARK: - Agent-Ready Screenshot, UI Driver & Test Events API

    func captureScreenshot(
        includeTree: Bool = true,
        maxWidth: Int = 720,
        includeImage: Bool = true,
        format: String = "jpeg",
        quality: Double = 0.78
    ) async throws -> LCDebugScreenshotResult {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/screenshot"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [
            URLQueryItem(name: "tree", value: includeTree ? "1" : "0"),
            URLQueryItem(name: "maxWidth", value: String(max(0, maxWidth))),
            URLQueryItem(name: "image", value: includeImage ? "1" : "0"),
            URLQueryItem(name: "format", value: format),
            URLQueryItem(name: "quality", value: String(format: "%.2f", min(max(0.2, quality), 1.0)))
        ]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        var req = authorizedRequest(url: url, method: "GET")
        req.timeoutInterval = 20
        return try await sendAndDecode(request: req, as: LCDebugScreenshotResult.self)
    }

    func driveUI(steps: [LCDebugDriveStep]) async throws -> LCDebugDriveResult {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let payload = LCDebugDriveRequestPayload(steps: steps)
        let bodyData: Data
        do {
            bodyData = try encoder.encode(payload)
        } catch {
            throw LCDebugClientError.encodingFailed
        }
        var req = authorizedRequest(
            url: base.appendingPathComponent("api/drive"),
            method: "POST",
            contentType: "application/json",
            timeout: Self.extendedRequestTimeout
        )
        req.httpBody = bodyData
        return try await sendAndDecode(request: req, as: LCDebugDriveResult.self)
    }

    func fetchTestEvents() async throws -> LCDebugTestEventsResult {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let req = authorizedRequest(url: base.appendingPathComponent("api/tests"), method: "GET")
        return try await sendAndDecode(request: req, as: LCDebugTestEventsResult.self)
    }

    // MARK: - Rich FLEX Runtime Inspection, Heap, Notifications, DB/FS & JIT-Less JS Scripting API

    private static func looksLikeHexOrRawAddress(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("0x") {
            return true
        }
        if UInt64(trimmed) != nil {
            return true
        }
        return false
    }

    func fetchRichViewHierarchy(maxDepth: Int = 16) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let clampedDepth = min(max(1, maxDepth), 32)
        var comp = URLComponents(url: base.appendingPathComponent("api/hierarchy"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [
            URLQueryItem(name: "rich", value: "1"),
            URLQueryItem(name: "maxDepth", value: String(clampedDepth))
        ]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: 20)
        return try await sendJSONValue(request: req)
    }

    func inspectRuntimeObject(handleOrAddr: String) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let trimmed = handleOrAddr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LCDebugClientError.invalidURL
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/object/inspect"), resolvingAgainstBaseURL: false)
        if Self.looksLikeHexOrRawAddress(trimmed) {
            comp?.queryItems = [URLQueryItem(name: "addr", value: trimmed)]
        } else {
            comp?.queryItems = [URLQueryItem(name: "handle", value: trimmed)]
        }
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: Self.defaultRequestTimeout)
        return try await sendJSONValue(request: req)
    }

    func evaluateRuntimeKVC(handleOrAddr: String, keyPath: String) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let trimmedTarget = handleOrAddr.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPath = keyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTarget.isEmpty, !trimmedPath.isEmpty else {
            throw LCDebugClientError.invalidURL
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/object/kvc"), resolvingAgainstBaseURL: false)
        var items: [URLQueryItem] = [
            URLQueryItem(name: "handle", value: trimmedTarget),
            URLQueryItem(name: "path", value: trimmedPath)
        ]
        if Self.looksLikeHexOrRawAddress(trimmedTarget) {
            items.append(URLQueryItem(name: "addr", value: trimmedTarget))
        }
        comp?.queryItems = items
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: Self.defaultRequestTimeout)
        return try await sendJSONValue(request: req)
    }

    func chooseHeapInstances(
        className: String,
        includeSubclasses: Bool = true,
        limit: Int = 50
    ) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let trimmedClass = className.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedClass.isEmpty else {
            throw LCDebugClientError.invalidURL
        }
        let clampedLimit = min(max(1, limit), 200)
        var comp = URLComponents(url: base.appendingPathComponent("api/heap/instances"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [
            URLQueryItem(name: "class", value: trimmedClass),
            URLQueryItem(name: "subclasses", value: includeSubclasses ? "1" : "0"),
            URLQueryItem(name: "limit", value: String(clampedLimit))
        ]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: Self.extendedRequestTimeout)
        return try await sendJSONValue(request: req)
    }

    func fetchHeapSnapshot(appOnly: Bool = true, limit: Int = 100) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let clampedLimit = min(max(1, limit), 500)
        var comp = URLComponents(url: base.appendingPathComponent("api/heap/snapshot"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [
            URLQueryItem(name: "appOnly", value: appOnly ? "1" : "0"),
            URLQueryItem(name: "limit", value: String(clampedLimit))
        ]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: Self.extendedRequestTimeout)
        return try await sendJSONValue(request: req)
    }

    func findHeapReferences(handleOrAddr: String, limit: Int = 50) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let trimmed = handleOrAddr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LCDebugClientError.invalidURL
        }
        let clampedLimit = min(max(1, limit), 200)
        var comp = URLComponents(url: base.appendingPathComponent("api/heap/refs"), resolvingAgainstBaseURL: false)
        var items: [URLQueryItem] = [
            URLQueryItem(name: "handle", value: trimmed),
            URLQueryItem(name: "limit", value: String(clampedLimit))
        ]
        if Self.looksLikeHexOrRawAddress(trimmed) {
            items.append(URLQueryItem(name: "addr", value: trimmed))
        }
        comp?.queryItems = items
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: Self.extendedRequestTimeout)
        return try await sendJSONValue(request: req)
    }

    func fetchNotificationObservers(
        appOnly: Bool = true,
        leakedOnly: Bool = false,
        limit: Int = 100
    ) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let clampedLimit = min(max(1, limit), 500)
        var comp = URLComponents(url: base.appendingPathComponent("api/notifications/observers"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [
            URLQueryItem(name: "appOnly", value: appOnly ? "1" : "0"),
            URLQueryItem(name: "leakedOnly", value: leakedOnly ? "1" : "0"),
            URLQueryItem(name: "limit", value: String(clampedLimit))
        ]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: 20)
        return try await sendJSONValue(request: req)
    }

    func listRuntimeDatabases() async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let req = authorizedRequest(
            url: base.appendingPathComponent("api/databases"),
            method: "GET",
            timeout: 20
        )
        return try await sendJSONValue(request: req)
    }

    func queryRuntimeDatabase(path: String, sql: String, maxRows: Int = 100) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let clampedMaxRows = min(max(1, maxRows), 500)
        let payload: [String: Any] = [
            "path": path,
            "sql": sql,
            "maxRows": clampedMaxRows
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else {
            throw LCDebugClientError.encodingFailed
        }
        var req = authorizedRequest(
            url: base.appendingPathComponent("api/databases/query"),
            method: "POST",
            contentType: "application/json",
            timeout: 25
        )
        req.httpBody = bodyData
        return try await sendJSONValue(request: req)
    }

    func listRuntimeSandboxFiles(relativePath: String = "") async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/fs/list"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [URLQueryItem(name: "path", value: relativePath)]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: 15)
        return try await sendJSONValue(request: req)
    }

    func readRuntimeSandboxFile(relativePath: String, maxBytes: Int = 32768) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let clampedBytes = min(max(256, maxBytes), 65536)
        var comp = URLComponents(url: base.appendingPathComponent("api/fs/read"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [
            URLQueryItem(name: "path", value: relativePath),
            URLQueryItem(name: "maxBytes", value: String(clampedBytes))
        ]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: 15)
        return try await sendJSONValue(request: req)
    }

}
