import Foundation
import AppleAuth

enum LCStoreAgentToolDownload {
    static let definitions: [LCAgentToolDefinition] = [
        LCAgentToolDefinition(
            name: "store_account_status",
            description: "Report whether a separate App Store StoreSession is saved. Does not expose the Apple Account identifier, cookies, tokens or credentials.",
            inputSchema: [
                "type": .string("object"),
                "additionalProperties": .bool(false),
                "properties": .object([:])
            ]
        ),
        LCAgentToolDefinition(
            name: "store_download",
            description: "Download the current eligible iOS App Store IPA using the separately saved Store account, then ask iOS FairPlay to process it on-device. No JIT or jailbreak. A granted App Group is required for staging; successful staging does not confirm system Media & Purchases authorization or that this device has license context for the app. Requires a numeric app_id, exact bundle_id and confirm: true after user approval. If Apple reports that a free-app license is required, LiveContainer requests it automatically only after verifying the current price is zero; it never attempts a paid purchase. Never accepts URLs or passwords. The encrypted original is retained when system decryption is unavailable.",
            inputSchema: [
                "type": .string("object"),
                "additionalProperties": .bool(false),
                "properties": .object([
                    "app_id": .object(["type": .string("integer"), "description": .string("Numeric Apple App Store track ID from store_discover.")]),
                    "bundle_id": .object(["type": .string("string"), "description": .string("Exact bundle ID returned by store_discover; checked again against Apple's Store offer and IPA metadata.")]),
                    "confirm": .object(["type": .string("boolean"), "description": .string("Required. The user must approve downloading this app before calling the tool.")])
                ]),
                "required": .array([.string("app_id"), .string("bundle_id"), .string("confirm")])
            ]
        )
    ]

    static func execute(
        name: String,
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        switch name {
        case "store_account_status":
            return accountStatus()
        case "store_download":
            return await download(args, progressHandler: progressHandler)
        default:
            return .init(content: "Unknown Store download tool '\(name)'.", isError: true)
        }
    }

    private static func accountStatus() -> LCAgentToolExecutionOutcome {
        do {
            let session = try LCStoreAccountSessionStore.load()
            return json([
                "session_saved": session != nil,
                "request_country": session.map { $0.requestCountryCode as Any } ?? NSNull(),
                "storefront": session.map { $0.storefront as Any } ?? NSNull(),
                "session_type": "App Store Configurator session; separate from Self-Signer"
            ])
        } catch {
            return failure("Could not read the local App Store session. Open Discover → App Store account and sign in again.")
        }
    }

    private static func download(
        _ args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        guard args.keys.allSatisfy({ ["app_id", "bundle_id", "confirm"].contains($0) }),
              case let .int(appID)? = args["app_id"],
              let bundleID = args["bundle_id"]?.stringValue,
              args["confirm"]?.boolValue == true else {
            return failure("Supply app_id, exact bundle_id, and confirm: true after the user approves the download.")
        }
        guard appID > 0, !bundleID.isEmpty else {
            return failure("The App Store ID and bundle ID are invalid.")
        }
        let account: LCStoreAccountSession
        do {
            guard let saved = try LCStoreAccountSessionStore.load() else {
                return failure("No separate App Store session is saved. Ask the user to sign in through Discover → App Store account; never ask for the password or verification code in chat.")
            }
            account = saved
        } catch {
            return failure("The separate App Store session is invalid. Ask the user to sign in again in Discover → App Store account.")
        }

        do {
            let found = try await LCStoreCatalog.search("id:\(appID)", country: account.requestCountryCode)
            guard let app = found.apps.first(where: { $0.trackId == appID }), app.bundleId == bundleID else {
                return failure("That app ID and bundle ID are not a matching App Store listing in the selected Store request country.")
            }
            await progressHandler?("App Store download", "Preparing \(app.trackName)…")
            let result = try await LCStoreNativeDownloadService.download(
                appID: appID,
                expectedBundle: bundleID,
                appName: app.trackName,
                account: account
            ) { transfer in
                guard transfer.phase == .downloading,
                      let fraction = transfer.fraction else { return }
                Task { @MainActor in
                    progressHandler?("App Store download \(Int(fraction * 100))%", ByteCountFormatter.string(
                        fromByteCount: transfer.receivedBytes,
                        countStyle: .file
                    ))
                }
            } onStage: { stage in
                Task { @MainActor in
                    progressHandler?("App Store download", "\(app.trackName): \(stage.agentDescription)")
                }
            }
            var payload: [String: Any] = [
                "downloaded": true,
                "app": result.appName,
                "bundle_id": result.bundleIdentifier,
                "request_country": result.requestCountryCode,
                "encrypted_ipa_path": result.encryptedIPA.path,
                "bytes": result.byteCount,
                "sha256": result.sha256,
                "encrypted_original_retained": true
            ]
            switch result.decryption {
            case let .decrypted(url, _, version):
                payload["decryption"] = "decrypted"
                payload["installable_ipa_path"] = url.path
                payload["version"] = version.map { $0 as Any } ?? NSNull()
                payload["note"] = "A redacted decrypted IPA is ready. Install it with install_ipa for a LiveContainer guest or signer_manage sideload_ipa for a standalone signed app."
            case .cancelled:
                payload["decryption"] = "cancelled"
                payload["note"] = "Local decryption was canceled. The encrypted original is retained; the user can retry in Discover → Decrypt."
            case .failed(let message):
                payload["decryption"] = "failed"
                payload["decryption_detail"] = message.hasPrefix("lc.store.") ? message.loc : message
                payload["note"] = "The encrypted original is retained. Explain the exact FairPlay error as a generic OS denial, not a confirmed account problem. LiveContainer created its App Group staging directory, but this does not prove iOS FairPlay can read the staged license. Mention possible system authorization or ownership, device license context, and staged-path policy causes without choosing one. Ask only whether the system Media & Purchases account matches the download account and directly owns the app, and whether the app has been installed and opened on this device; never ask for account identifiers or credentials. Do not pass the encrypted path to install tools or claim it is runnable."
            }
            return json(payload)
        } catch {
            await progressHandler?("App Store download failed", safeError(error))
            return failure(safeError(error))
        }
    }

    private static func safeError(_ error: Error) -> String {
        if let accountError = error as? LCStoreAccountError {
            return accountError.localizationKey.loc
        }
        if let downloadError = error as? LCStoreDownloadError {
            return downloadError.localizedMessage
        }
        if let appleError = error as? AppleAuthError {
            return "The App Store request failed (code \(appleError.code)). Check the separate Store session and try again."
        }
        if let decryptError = error as? LCStoreDecryptLocalizedError {
            return decryptError.localizedMessage
        }
        return error.localizedDescription
    }

    private static func failure(_ message: String) -> LCAgentToolExecutionOutcome {
        .init(content: message, isError: true)
    }

    private static func json(_ object: [String: Any]) -> LCAgentToolExecutionOutcome {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return failure("Could not encode the Store result.")
        }
        return .init(content: String(decoding: data, as: UTF8.self))
    }
}
