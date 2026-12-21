import Foundation
import Security
import AppleAuth

struct LCStoreTestFlightDownloadReceipt: Identifiable, Sendable {
    let id = UUID()
    let app: LCStoreTestFlightApp
    let file: URL
    let archive: TestFlightArchiveInfo
    let downloadedBytes: UInt64
}

enum LCStoreTestFlightService {
    private static let testFlightHeaders: [String: String] = [
        "User-Agent": "Oasis/4.1.0 OasisBuild/587.3 (Macintosh; OS X 26.4.1; 25E253) AppleWebKit/1624.1.16.11.4 AMS/1 (dt:1) TSE/0",
        "X-Apple-Device-Model": "Mac15,8",
        "X-Apple-TA-Device": "MacFamily20,1 iPad14,5",
        "X-Apple-TestFlight-iOS": "1",
        "X-Apple-Rosetta-Available": "0",
    ]

    struct SignedIn: Sendable {
        let account: LCStoreTestFlightAccount
        let client: TestFlightClient
    }

    static func signIn(
        accountIdentifier: String,
        password: String,
        verificationCode: @escaping @Sendable () async throws -> String
    ) async throws -> SignedIn {
        let identifier = accountIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty, identifier.count <= 320, !password.isEmpty else {
            throw LCStoreTestFlightSessionError.invalidRecord
        }
        let previous = try LCStoreTestFlightSessionStore.load()
        // Use an in-memory identity. Only the resulting beta session goes in Keychain.
        let device = try AppleAuth.Device(platform: .mac, model: "Mac15,8")
        let storeSession: StoreSession
        do {
            try await device.provision()
            let account = try await device.login(
                email: identifier, password: password,
                verification: Verification(code: verificationCode)
            )
            storeSession = try await device.loginStoreWithPET(email: identifier, account: account)
            try await device.close()
        } catch {
            try? await device.close()
            throw error
        }
        try Task.checkCancellation()
        let hardware: Data
        if let previous, previous.accountIdentifier.caseInsensitiveCompare(identifier) == .orderedSame {
            hardware = previous.hardwareIdentifier
        } else {
            hardware = try randomHardwareIdentifier()
        }
        let client = try await TestFlightClient.fromStoreSession(
            storeSession,
            hardware20: hardware,
            macHeaders: testFlightHeaders,
            options: TestFlightOptions(
                deviceModel: "iPhone",
                deviceName: "LiveContainer"
            )
        )
        let account = LCStoreTestFlightAccount(
            accountIdentifier: identifier,
            accountID: storeSession.accountID,
            hardwareIdentifier: hardware,
            serializedSession: try await client.serialize()
        )
        try Task.checkCancellation()
        try LCStoreTestFlightSessionStore.save(account)
        return SignedIn(account: account, client: client)
    }

    static func restore(_ account: LCStoreTestFlightAccount) async throws -> TestFlightClient {
        try await TestFlightClient.deserialize(account.serializedSession)
    }

    static func persist(_ client: TestFlightClient, account: LCStoreTestFlightAccount) async throws -> LCStoreTestFlightAccount {
        let updated = LCStoreTestFlightAccount(
            accountIdentifier: account.accountIdentifier,
            accountID: account.accountID,
            hardwareIdentifier: account.hardwareIdentifier,
            serializedSession: try await client.serialize()
        )
        try LCStoreTestFlightSessionStore.save(updated)
        return updated
    }

    static func catalog(using client: TestFlightClient) async throws -> [LCStoreTestFlightApp] {
        try LCStoreTestFlightCatalog.decode(await client.catalog())
    }

    static func download(
        _ app: LCStoreTestFlightApp,
        using client: TestFlightClient
    ) async throws -> LCStoreTestFlightDownloadReceipt {
        let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Store/TestFlight", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: root.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = root
        try mutable.setResourceValues(values)

        let id = UUID().uuidString
        let jobDirectory = root.appendingPathComponent("." + id, isDirectory: true)
        let finished = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: jobDirectory, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: jobDirectory.path)
        let safeName = String(app.name.unicodeScalars.filter {
            CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_")).contains($0)
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        let destination = jobDirectory.appendingPathComponent((safeName.isEmpty ? app.bundleIdentifier : safeName) + ".ipa")
        do {
            let result = try await client.download(bundle: app.bundleIdentifier, to: destination, includeSinf: true)
            try Task.checkCancellation()
            guard result.archive.bundle == app.bundleIdentifier, result.downloadedBytes > 0,
                  result.archive.members > 0 else { throw LCStoreTestFlightSessionError.invalidRecord }
            // The native downloader leaves its transport and install-metadata artifacts beside the IPA.
            // Keep the normalized IPA only; it is the user-requested output.
            for item in try FileManager.default.contentsOfDirectory(at: jobDirectory, includingPropertiesForKeys: nil)
            where item != destination {
                try? FileManager.default.removeItem(at: item)
            }
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: destination.path)
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: jobDirectory, to: finished)
            return LCStoreTestFlightDownloadReceipt(
                app: app,
                file: finished.appendingPathComponent(destination.lastPathComponent),
                archive: result.archive,
                downloadedBytes: result.downloadedBytes
            )
        } catch {
            try? FileManager.default.removeItem(at: jobDirectory)
            throw error
        }
    }

    private static func randomHardwareIdentifier() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 20)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw LCStoreTestFlightSessionError.keychain(status) }
        return Data(bytes)
    }
}
