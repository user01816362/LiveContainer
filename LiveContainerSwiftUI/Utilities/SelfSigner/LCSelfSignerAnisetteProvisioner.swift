//
//  LCSelfSignerAnisetteProvisioner.swift
//  LiveContainerSwiftUI
//
//  Provisions a fresh Anisette (ADI) identity through a remote anisette server's
//  WebSocket provisioning session. Apple's SPIM / PTM-TK exchanges use the
//  minimal GrandSlam headers, while the remote server runs the local ADI library.
//

import Foundation
import AnisetteKit
import SideSign

enum LCSelfSignerAnisetteProvisioner {
    private static let defaultStartURL = "https://gsa.apple.com/grandslam/MidService/startMachineProvisioning"
    private static let defaultFinishURL = "https://gsa.apple.com/grandslam/MidService/finishMachineProvisioning"
    private static let lookupURL = URL(string: "https://gsa.apple.com/grandslam/GsService2/lookup")!

    static func provision(serverURL: URL, deviceUUID: UUID) async throws -> Data {
        let headers = makeHeaders(deviceUUID: deviceUUID)
        let urls = await lookupProvisioningURLs(headers: headers)
        let spim = try await fetchSPIM(url: urls.start, headers: headers)

        // The remote provider owns the /v3/provisioning_session WebSocket:
        // GiveIdentifier -> GiveStartProvisioningData -> GiveEndProvisioningData.
        let provider = SideSign.RemoteAnisetteDataProvider(serverURL: serverURL)
        let identifier = withUnsafeBytes(of: deviceUUID.uuid) { Array($0) }
        let (cpim, session) = try await provider.startProvision(
            libDir: "",
            provisioningDir: "",
            identifier: identifier,
            spim: [UInt8](spim)
        )

        let (ptm, tk) = try await fetchPTMTK(url: urls.finish, cpim: cpim, headers: headers)
        return try await provider.endProvision(
            libDir: "",
            provisioningDir: "",
            identifier: identifier,
            session: session,
            ptm: [UInt8](ptm),
            tk: [UInt8](tk)
        )
    }

    private static func makeHeaders(deviceUUID: UUID) -> [String: String] {
        [
            "Content-Type": "text/x-xml-plist",
            "Accept": "text/x-xml-plist",
            "X-Mme-Client-Info": LCAnisetteDefaults.clientInfo,
            "User-Agent": LCAnisetteDefaults.userAgent,
            "X-Xcode-Version": "14.2 (14C18)",
            "X-Apple-App-Info": "com.apple.gs.xcode.auth",
            "X-Mme-Device-Id": deviceUUID.uuidString.uppercased(),
            "X-Apple-I-MD-LU": AnisetteConstants.defaultLocalUserID,
            "Connection": "close"
        ]
    }

    private static func lookupProvisioningURLs(headers: [String: String]) async -> (start: URL, finish: URL) {
        if let (data, response) = try? await send(URLRequest(url: lookupURL, headers: headers)),
           (response as? HTTPURLResponse)?.statusCode == 200,
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let urls = plist["urls"] as? [String: String],
           let start = urls["midStartProvisioning"].flatMap(URL.init(string:)),
           let finish = urls["midFinishProvisioning"].flatMap(URL.init(string:)) {
            return (start, finish)
        }
        return (URL(string: defaultStartURL)!, URL(string: defaultFinishURL)!)
    }

    private static func fetchSPIM(url: URL, headers: [String: String]) async throws -> Data {
        let body = try PropertyListSerialization.data(fromPropertyList: ["Header": [:], "Request": [:]], format: .xml, options: 0)
        let (data, response) = try await send(URLRequest(url: url, headers: headers, body: body))
        try checkStatus(response)
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let dict = plist["Response"] as? [String: Any],
              let spimString = dict["spim"] as? String,
              let spim = Data(base64Encoded: spimString), !spim.isEmpty else {
            throw LCSelfSignerError.anisetteFailed("Apple's provisioning response did not contain a valid SPIM.")
        }
        return spim
    }

    private static func fetchPTMTK(url: URL, cpim: Data, headers: [String: String]) async throws -> (ptm: Data, tk: Data) {
        let body = try PropertyListSerialization.data(
            fromPropertyList: ["Header": [:], "Request": ["cpim": cpim.base64EncodedString()]],
            format: .xml,
            options: 0
        )
        let (data, response) = try await send(URLRequest(url: url, headers: headers, body: body))
        try checkStatus(response)
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let dict = plist["Response"] as? [String: Any],
              let ptmString = dict["ptm"] as? String,
              let tkString = dict["tk"] as? String,
              let ptm = Data(base64Encoded: ptmString),
              let tk = Data(base64Encoded: tkString),
              !ptm.isEmpty, !tk.isEmpty else {
            throw LCSelfSignerError.anisetteFailed("Apple's provisioning response did not contain valid PTM/TK data.")
        }
        return (ptm, tk)
    }

    private static func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        var req = request
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 20
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        return try await session.data(for: req)
    }

    private static func checkStatus(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw LCSelfSignerError.anisetteFailed("Apple's device provisioning endpoint returned HTTP \(code). Pick another Anisette server or try again later.")
        }
    }
}

private extension URLRequest {
    init(url: URL, headers: [String: String], body: Data? = nil) {
        self.init(url: url)
        self.httpMethod = body == nil ? "GET" : "POST"
        self.httpBody = body
        for (key, value) in headers {
            setValue(value, forHTTPHeaderField: key)
        }
    }
}
