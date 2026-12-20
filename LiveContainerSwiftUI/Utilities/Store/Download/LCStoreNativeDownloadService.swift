import Foundation
import AppleAuth

enum LCStoreDownloadError: LocalizedError, Sendable {
    case invalidApp
    case bundleMismatch
    case unsafeNativeOutput
    case noAccount

    var errorDescription: String? {
        switch self {
        case .invalidApp:
            "The App Store returned an invalid app identifier or offer."
        case .bundleMismatch:
            "The App Store offer does not match the selected app."
        case .unsafeNativeOutput:
            "The native Store client returned an invalid download location."
        case .noAccount:
            "Sign in to the separate App Store account before downloading."
        }
    }
}

enum LCStoreDownloadedDecryption: Sendable {
    case decrypted(URL, bundleIdentifier: String?, version: String?)
    case missingCredential
    case credentialMismatch
    case failed(String)
}

enum LCStoreDownloadStage: Sendable, Equatable {
    case downloading
    case validating
    case decrypting

    var localizationKey: String {
        switch self {
        case .downloading: "lc.store.download.downloading"
        case .validating: "lc.store.download.validating"
        case .decrypting: "lc.store.download.decrypting"
        }
    }

    var agentDescription: String {
        switch self {
        case .downloading: "Downloading the encrypted IPA"
        case .validating: "Validating the Store package"
        case .decrypting: "Trying local FairPlay decryption"
        }
    }
}

struct LCStoreDownloadResult: Identifiable, Sendable {
    let id = UUID()
    let appName: String
    let bundleIdentifier: String
    let accountCountry: String
    let encryptedIPA: URL
    let byteCount: UInt64
    let sha256: String
    let decryption: LCStoreDownloadedDecryption
}

private actor LCStoreDownloadGate {
    static let shared = LCStoreDownloadGate()
    private var occupied = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !occupied {
            occupied = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            occupied = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

enum LCStoreNativeDownloadService {
    static func download(
        appID: Int,
        expectedBundle: String,
        appName: String,
        account: LCStoreAccountSession,
        acquireFreeLicense: Bool,
        onProgress: @escaping @Sendable (NativeDownloadTransferProgress) -> Void = { _ in },
        onStage: @escaping @Sendable (LCStoreDownloadStage) -> Void = { _ in }
    ) async throws -> LCStoreDownloadResult {
        guard appID > 0, !expectedBundle.isEmpty,
              LCStoreCatalog.countries.contains(account.countryCode) else {
            throw LCStoreDownloadError.invalidApp
        }

        await LCStoreDownloadGate.shared.acquire()
        do {
            try Task.checkCancellation()
            let result = try await performDownload(
                appID: UInt64(appID),
                expectedBundle: expectedBundle,
                appName: appName,
                account: account,
                acquireFreeLicense: acquireFreeLicense,
                onProgress: onProgress,
                onStage: onStage
            )
            await LCStoreDownloadGate.shared.release()
            return result
        } catch {
            await LCStoreDownloadGate.shared.release()
            throw error
        }
    }

    private static func performDownload(
        appID: UInt64,
        expectedBundle: String,
        appName: String,
        account: LCStoreAccountSession,
        acquireFreeLicense: Bool,
        onProgress: @escaping @Sendable (NativeDownloadTransferProgress) -> Void,
        onStage: @escaping @Sendable (LCStoreDownloadStage) -> Void
    ) async throws -> LCStoreDownloadResult {
        let session = try StoreSession(plist: account.propertyList)
        guard session.protocol == .configurator,
              session.accountID == account.accountID,
              session.storefront == account.storefront else {
            throw LCStoreAccountError.invalidSession
        }

        let fileManager = FileManager.default
        let work = fileManager.temporaryDirectory
            .appendingPathComponent("LCStoreDownload-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        try fileManager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: work.path)
        defer { try? fileManager.removeItem(at: work) }
        let staged = work.appendingPathComponent("verified.ipa")

        let client = try await AppStoreIosClient(
            session: session,
            country: account.countryCode.lowercased()
        )
        let transfer: AppStoreDownload
        do {
            let offer = try await client.offer(appID: appID)
            guard offer.appId == appID, offer.bundle == expectedBundle else {
                throw LCStoreDownloadError.bundleMismatch
            }
            if acquireFreeLicense {
                // AppleAuth independently verifies the current public price is zero
                // before it submits this one explicit free-license request.
                _ = try await client.acquireFree(appID: appID)
            }

            NativeDownloadTransfer.reset()
            onStage(.downloading)
            let progressTask = Task.detached {
                var validating = false
                while !Task.isCancelled {
                    let progress = NativeDownloadTransfer.current()
                    if progress.phase == .completed, !validating {
                        validating = true
                        onStage(.validating)
                    }
                    onProgress(progress)
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            defer { progressTask.cancel() }
            transfer = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await client.download(appID: appID, to: staged, includeSinf: true)
            } onCancel: {
                NativeDownloadTransfer.cancel()
            }
            onProgress(NativeDownloadTransfer.current())
            try protectTree(at: work)
            try await client.close()
        } catch {
            try? await client.close()
            throw error
        }
        try Task.checkCancellation()
        guard transfer.offer.bundle == expectedBundle,
              transfer.offer.appId == appID,
              transfer.path == staged.path,
              let members = transfer.members, members > 0,
              transfer.mainCryptids != nil,
              transfer.bytes > 0,
              transfer.sha256.count == 64,
              transfer.sha256.allSatisfy(\.isHexDigit) else {
            throw LCStoreDownloadError.unsafeNativeOutput
        }
        let material = URL(fileURLWithPath: transfer.materialDirectory, isDirectory: true).standardizedFileURL
        guard material.deletingLastPathComponent().standardizedFileURL == work.standardizedFileURL,
              material.lastPathComponent.hasPrefix("verified.ipa.appstore-") else {
            throw LCStoreDownloadError.unsafeNativeOutput
        }

        let downloads = try downloadsDirectory()
        let encrypted = uniqueDestination(
            directory: downloads,
            name: "\(appID)-\(safeFilename(appName)).ipa"
        )
        try fileManager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: staged.path)
        try fileManager.moveItem(at: staged, to: encrypted)
        do {
            try fileManager.removeItem(at: work)
        } catch {
            try? fileManager.removeItem(at: encrypted)
            throw error
        }

        let decryption: LCStoreDownloadedDecryption
        let credentials = LCStoreCredentialStore.credentials()
        if credentials.isEmpty {
            decryption = .missingCredential
        } else {
            onStage(.decrypting)
            let decrypted = LCStoreDecryptService.outputURL(
                for: encrypted,
                in: LCPath.docPath.appendingPathComponent("Decrypted", isDirectory: true)
            )
            do {
                let decryptTask = Task.detached(priority: .userInitiated) {
                    try await LCStoreDecryptService.decrypt(
                        source: encrypted,
                        destination: decrypted,
                        credentials: credentials,
                        options: LCStoreDecryptOptions(redactAccountData: true)
                    )
                }
                let value: LCStoreDecryptResult
                do {
                    value = try await withTaskCancellationHandler {
                        try await decryptTask.value
                    } onCancel: {
                        decryptTask.cancel()
                    }
                } catch is CancellationError {
                    decryption = .failed("Decryption was canceled. The encrypted original is kept.")
                    return LCStoreDownloadResult(
                        appName: appName,
                        bundleIdentifier: expectedBundle,
                        accountCountry: account.countryCode,
                        encryptedIPA: encrypted,
                        byteCount: transfer.bytes,
                        sha256: transfer.sha256,
                        decryption: decryption
                    )
                }
                guard value.bundleIdentifier == expectedBundle else {
                    try? fileManager.removeItem(at: value.outputURL)
                    throw LCFairPlayError.bundleMismatch
                }
                decryption = .decrypted(
                    value.outputURL,
                    bundleIdentifier: value.bundleIdentifier,
                    version: value.version
                )
            } catch let failure as LCFairPlayError {
                switch failure {
                case .credentialMismatch:
                    decryption = .credentialMismatch
                default:
                    decryption = .failed(safeDecryptionMessage(failure))
                }
            } catch {
                decryption = .failed(safeDecryptionMessage(error))
            }
        }

        return LCStoreDownloadResult(
            appName: appName,
            bundleIdentifier: expectedBundle,
            accountCountry: account.countryCode,
            encryptedIPA: encrypted,
            byteCount: transfer.bytes,
            sha256: transfer.sha256,
            decryption: decryption
        )
    }

    private static func downloadsDirectory() throws -> URL {
        let directory = LCPath.docPath.appendingPathComponent("StoreDownloads", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: directory.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = directory
        try mutable.setResourceValues(values)
        return directory
    }

    private static func protectTree(at root: URL) throws {
        let fm = FileManager.default
        try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: root.path)
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        ) else { return }
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true,
                  values.isRegularFile == true || values.isDirectory == true else { continue }
            try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        }
    }

    private static func uniqueDestination(directory: URL, name: String) -> URL {
        var result = directory.appendingPathComponent(name)
        var suffix = 2
        while FileManager.default.fileExists(atPath: result.path) {
            result = directory.appendingPathComponent("\(name.dropLast(4))-\(suffix).ipa")
            suffix += 1
        }
        return result
    }

    private static func safeFilename(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_"))
        let compact = value.unicodeScalars.map { allowed.contains($0) ? String($0) : "-" }.joined()
        let trimmed = compact.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "-")))
        return String((trimmed.isEmpty ? "app" : trimmed).prefix(64))
    }

    private static func safeDecryptionMessage(_ error: Error) -> String {
        if let failure = error as? LCFairPlayError { return failure.localizationKey }
        return error.localizedDescription
    }
}
