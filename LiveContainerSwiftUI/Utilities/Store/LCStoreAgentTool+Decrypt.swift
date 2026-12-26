//  LCStoreAgentTool+Decrypt.swift
//  LiveContainerSwiftUI
//
//  Local-only system FairPlay decryption tool. It never receives Apple or
//  Developer Portal credentials and never opens a remote URL.

import Foundation

enum LCStoreAgentToolDecrypt {
    static let definitions: [LCAgentToolDefinition] = [
        LCAgentToolDefinition(
            name: "store_decrypt",
            description: "Ask iOS system FairPlay to process a local encrypted IPA. A granted App Group is required for staging. System Media & Purchases authorization and device-side license context are separate from Discover Store sign-in. A system denial is generic; do not claim its cause from EPERM/EACCES alone. No JIT, jailbreak or credential import. The tool accepts only a local sandbox path, requires confirm: true, and never accepts App Store/TestFlight URLs or credentials.",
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
        guard name == "store_decrypt" else {
            return LCAgentToolExecutionOutcome(content: "Unknown Store decrypt tool '\(name)'.", isError: true)
        }
        return await decrypt(args)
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
        let output = LCStoreDecryptService.outputURL(
            for: source,
            in: LCPath.docPath.appendingPathComponent("Decrypted", isDirectory: true)
        )
        let options = LCStoreDecryptOptions(redactAccountData: args["redact"]?.boolValue ?? true)
        do {
            let decryptTask = Task.detached(priority: .userInitiated) {
                try await LCStoreDecryptService.decrypt(
                    source: source,
                    destination: output,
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
                "note": "System FairPlay decrypted the local IPA. Install it with install_ipa for a LiveContainer guest, or signer_manage sideload_ipa for a standalone signed app."
            ])
        } catch {
            return failure(localized(error))
        }
    }

    private static func localized(_ error: Error) -> String {
        if let failure = error as? LCStoreDecryptLocalizedError { return failure.localizedMessage }
        return error.localizedDescription
    }

    private static func failure(_ message: String) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(content: message, isError: true)
    }

    private static func textJSON(_ object: [String: Any]) -> LCAgentToolExecutionOutcome {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return failure("Could not encode the result.")
        }
        return LCAgentToolExecutionOutcome(content: String(decoding: data, as: UTF8.self))
    }
}
