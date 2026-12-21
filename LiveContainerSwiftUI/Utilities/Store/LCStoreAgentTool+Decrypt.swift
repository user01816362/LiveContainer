//  LCStoreAgentTool+Decrypt.swift
//  LiveContainerSwiftUI
//
//  Agent tools for the isolated, file-based decrypt flow. No Apple Account
//  access and no credential bytes ever enter Agent chat.

import Foundation

enum LCStoreAgentToolDecrypt {
    static let definitions: [LCAgentToolDefinition] = [
        LCAgentToolDefinition(
            name: "store_credential_status",
            description: "Report whether a local FairPlay credential is already imported in Discover. Never reveals credential bytes and never contacts Apple.",
            inputSchema: [
                "type": .string("object"),
                "additionalProperties": .bool(false),
                "properties": .object([:])
            ]
        ),
        LCAgentToolDefinition(
            name: "store_decrypt",
            description: "Decrypt a local FairPlay-encrypted IPA using the credential already stored by Discover. No downloads, no Apple Account access, no jailbreak. The input must be a local IPA inside Documents/, AppGroup/, StudioProjects/ or tmp/. Requires confirm: true. Never pass App Store or TestFlight links here and never paste credential bytes into chat.",
            inputSchema: [
                "type": .string("object"),
                "additionalProperties": .bool(false),
                "properties": .object([
                    "ipa_path": .object(["type": .string("string"), "description": .string("Local encrypted IPA path under Documents/, AppGroup/, StudioProjects/ or tmp/.")]),
                    "redact": .object(["type": .string("boolean"), "description": .string("Remove SC_Info and account identifiers from the decrypted IPA. Defaults to true.")]),
                    "confirm": .object(["type": .string("boolean"), "description": .string("Required explicit confirmation for a file-mutating operation.")])
                ]),
                "required": .array([.string("ipa_path"), .string("confirm")])
            ]
        )
    ]

    static func execute(name: String, args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        switch name {
        case "store_credential_status":
            return status()
        case "store_decrypt":
            return await decrypt(args)
        default:
            return LCAgentToolExecutionOutcome(
                content: "Unknown Store decrypt tool '\(name)'.", isError: true
            )
        }
    }

    private static func status() -> LCAgentToolExecutionOutcome {
        let payload: [String: Any] = [
            "imported": LCStoreCredentialStore.hasCredential(),
        ]
        return textJSON(payload)
    }

    private static func decrypt(_ args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard args.keys.allSatisfy({ ["ipa_path", "redact", "confirm"].contains($0) }),
              let rawPath = args["ipa_path"]?.stringValue else {
            return failure("Supply only a local ipa_path, optional redact and confirm.")
        }
        guard args["confirm"]?.boolValue == true else {
            return failure("Decryption writes a new IPA. Ask the user first, then call again with confirm: true.")
        }
        let source: URL
        switch LCAgentLiveContainerTools.resolveAllowedLocalArtifactPath(rawPath) {
        case .failure(let outcome): return outcome
        case .success(let url): source = url
        }
        let credentials = LCStoreCredentialStore.credentials()
        guard !credentials.isEmpty else {
            return failure("No credential is imported. Ask the user to import it in Discover → Decrypt. Never ask them to paste it into chat.")
        }
        let redact = args["redact"]?.boolValue ?? true
        let output = LCStoreDecryptService.outputURL(
            for: source,
            in: LCPath.docPath.appendingPathComponent("Decrypted", isDirectory: true)
        )
        let options = LCStoreDecryptOptions(redactAccountData: redact)
        do {
            let decryptTask = Task.detached(priority: .userInitiated) {
                try await LCStoreDecryptService.decrypt(
                    source: source,
                    destination: output,
                    credentials: credentials,
                    options: options
                )
            }
            let result = try await withTaskCancellationHandler {
                try await decryptTask.value
            } onCancel: {
                decryptTask.cancel()
            }
            return textJSON([
                "path": result.outputURL.path,
                "decryptedSlices": result.decryptedSliceCount,
                "redacted": result.redacted,
                "bundleID": result.bundleIdentifier ?? NSNull(),
                "displayName": result.displayName ?? NSNull(),
                "version": result.version ?? NSNull(),
                "note": "A decrypted IPA is not an App Store download. Install it as a LiveContainer guest with install_ipa, or sign and install it with signer_manage sideload_ipa."
            ])
        } catch {
            return failure(localized(error))
        }
    }

    private static func localized(_ error: Error) -> String {
        if let failure = error as? LCFairPlayError { return failure.localizationKey.loc }
        if let failure = error as? LCStoreCredentialError { return failure.localizationKey.loc }
        return error.localizedDescription
    }

    private static func failure(_ message: String) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(content: message, isError: true)
    }

    private static func textJSON(_ object: [String: Any]) -> LCAgentToolExecutionOutcome {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return failure("Could not encode the result.")
        }
        return LCAgentToolExecutionOutcome(
            content: String(decoding: data, as: UTF8.self)
        )
    }
}
