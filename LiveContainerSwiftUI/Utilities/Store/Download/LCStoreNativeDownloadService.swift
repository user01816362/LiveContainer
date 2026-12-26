import Foundation
import AppleAuth

enum LCStoreDownloadError: LocalizedError, Sendable {
    case invalidApp
    case bundleMismatch
    case licenseRequired
    case freeLicenseNotConfirmed(String)
    case unsafeNativeOutput
    case noAccount

    var errorDescription: String? {
        switch self {
        case .invalidApp:
            "The App Store returned an invalid app identifier or offer."
        case .bundleMismatch:
            "The App Store offer does not match the selected app."
        case .licenseRequired:
            "Apple requires an App Store license before downloading this app."
        case .freeLicenseNotConfirmed(let details):
            "Apple did not confirm the free-app license. \(details)"
        case .unsafeNativeOutput:
            "The native Store client returned an invalid download location."
        case .noAccount:
            "Sign in to the separate App Store account before downloading."
        }
    }

    var localizedMessage: String {
        switch self {
        case .licenseRequired:
            "lc.store.download.licenseRequired".loc
        case .freeLicenseNotConfirmed(let details):
            "lc.store.download.freeLicenseNotConfirmed %@".localizeWithFormat(details)
        default:
            localizedDescription
        }
    }
}

enum LCStoreDownloadedDecryption: Sendable {
    case decrypted(URL, bundleIdentifier: String?, version: String?)
    case cancelled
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
        case .validating: "Validating the package before publishing; cancellation may take a moment"
        case .decrypting: "Trying local FairPlay decryption"
        }
    }
}

struct LCStoreDownloadResult: Identifiable, Sendable {
    let id = UUID()
    let appName: String
    let bundleIdentifier: String
    let requestCountryCode: String
    let encryptedIPA: URL
    let byteCount: UInt64
    let sha256: String
    let decryption: LCStoreDownloadedDecryption
}

private actor LCStoreDownloadGate {
    static let shared = LCStoreDownloadGate()
    private var occupied = false
    private var waitOrder: [UUID] = []
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    func acquire() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if !occupied {
                    occupied = true
                    continuation.resume()
                } else {
                    waitOrder.append(id)
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let continuation = waiters.removeValue(forKey: id) else { return }
        waitOrder.removeAll { $0 == id }
        continuation.resume(throwing: CancellationError())
    }

    func release() {
        while !waitOrder.isEmpty {
            let id = waitOrder.removeFirst()
            guard let continuation = waiters.removeValue(forKey: id) else { continue }
            continuation.resume()
            return
        }
        occupied = false
    }
}

enum LCStoreNativeDownloadService {
    static func download(
        appID: Int,
        expectedBundle: String,
        appName: String,
        account: LCStoreAccountSession,
        tracker: NativeDownloadTransfer = NativeDownloadTransfer(),
        onProgress: @escaping @Sendable (NativeDownloadTransferProgress) -> Void = { _ in },
        onStage: @escaping @Sendable (LCStoreDownloadStage) -> Void = { _ in }
    ) async throws -> LCStoreDownloadResult {
        guard appID > 0, !expectedBundle.isEmpty,
              LCStoreCatalog.countries.contains(account.requestCountryCode) else {
            throw LCStoreDownloadError.invalidApp
        }

        try await LCStoreDownloadGate.shared.acquire()
        do {
            try Task.checkCancellation()
            let result: LCStoreDownloadResult
            do {
                result = try await performDownload(
                    appID: UInt64(appID),
                    expectedBundle: expectedBundle,
                    appName: appName,
                    account: account,
                    acquireFreeLicense: false,
                    tracker: tracker,
                    onProgress: onProgress,
                    onStage: onStage
                )
            } catch let error as LCStoreDownloadError {
                guard case .licenseRequired = error else { throw error }
                try Task.checkCancellation()
                result = try await performDownload(
                    appID: UInt64(appID),
                    expectedBundle: expectedBundle,
                    appName: appName,
                    account: account,
                    acquireFreeLicense: true,
                    tracker: tracker,
                    onProgress: onProgress,
                    onStage: onStage
                )
            }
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
        tracker: NativeDownloadTransfer,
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
            country: account.requestCountryCode.lowercased(),
            downloadTransport: { try await tracker.download($0, to: $1) }
        )
        let transfer: AppStoreDownload
        var progressTask: Task<Void, Never>?
        do {
            let offer = try await client.offer(appID: appID)
            guard offer.appId == appID, offer.bundle == expectedBundle else {
                throw LCStoreDownloadError.bundleMismatch
            }
            if acquireFreeLicense {
                // The native Store client independently verifies the current
                // public price is zero before submitting a free-license request.
                _ = try await client.acquireFree(appID: appID)
            }

            onStage(.downloading)
            progressTask = Task.detached {
                var validating = false
                while !Task.isCancelled {
                    let progress = tracker.current()
                    if progress.phase == .completed, !validating {
                        validating = true
                        onStage(.validating)
                    }
                    if progress.phase == .downloading {
                        onProgress(progress)
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            transfer = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await client.download(appID: appID, to: staged, includeSinf: true)
            } onCancel: {
                tracker.cancel()
            }
            progressTask?.cancel()
            if let progressTask { await progressTask.value }
            progressTask = nil
            try Task.checkCancellation()
            try protectTree(at: work)
            try await client.close()
        } catch let error as AppleAuthError where error.kind == .storeLicenseRequired {
            progressTask?.cancel()
            if let progressTask { await progressTask.value }
            try? await client.close()
            throw LCStoreDownloadError.licenseRequired
        } catch let error as AppleAuthError where error.message.hasPrefix("Free-app acquisition was not confirmed") {
            progressTask?.cancel()
            if let progressTask { await progressTask.value }
            try? await client.close()
            let prefix = "Free-app acquisition was not confirmed"
            let details = String(error.message.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            throw LCStoreDownloadError.freeLicenseNotConfirmed(details)
        } catch {
            progressTask?.cancel()
            if let progressTask { await progressTask.value }
            try? await client.close()
            throw error
        }
        try Task.checkCancellation()
        guard transfer.offer.bundle == expectedBundle,
              transfer.offer.appId == appID,
              transfer.path == staged.path,
              let members = transfer.members, members > 0,
              transfer.mainCryptids != nil,
              transfer.packageValidated == true,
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

        onStage(.decrypting)
        let decrypted = LCStoreDecryptService.outputURL(
            for: encrypted,
            in: LCPath.docPath.appendingPathComponent("Decrypted", isDirectory: true)
        )
        let decryption: LCStoreDownloadedDecryption
        do {
            let decryptTask = Task.detached(priority: .userInitiated) {
                try await LCStoreDecryptService.decrypt(
                    source: encrypted,
                    destination: decrypted,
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
                return LCStoreDownloadResult(
                    appName: appName,
                    bundleIdentifier: expectedBundle,
                    requestCountryCode: account.requestCountryCode,
                    encryptedIPA: encrypted,
                    byteCount: transfer.bytes,
                    sha256: transfer.sha256,
                    decryption: .cancelled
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
        } catch {
            decryption = .failed(safeDecryptionMessage(error))
        }

        return LCStoreDownloadResult(
            appName: appName,
            bundleIdentifier: expectedBundle,
            requestCountryCode: account.requestCountryCode,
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
        if let failure = error as? LCStoreDecryptLocalizedError { return failure.localizedMessage }
        return error.localizedDescription
    }
}
