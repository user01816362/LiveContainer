//  LCFairPlayError.swift
//  LiveContainerSwiftUI
//
//  Errors and structured, non-speculative guidance for the isolated system
//  FairPlay and IPA staging flow.

import Darwin
import Foundation

struct LCStoreDecryptFailure: Sendable {
    let title: String
    let reason: String
    let advice: String?
    let isCertain: Bool
    let technicalDetail: String?
}

protocol LCStoreDecryptLocalizedError: LocalizedError {
    var localizedMessage: String { get }
    var structuredFailure: LCStoreDecryptFailure { get }
}

/// Preserves the underlying FairPlay error while attaching credential-free
/// environment and per-attempt diagnostics for the UI.
struct LCStoreDecryptDiagnosticError: LCStoreDecryptLocalizedError, Sendable {
    let underlying: LCFairPlayError
    let detail: String

    var errorDescription: String? { underlying.errorDescription }
    var localizationKey: String { underlying.localizationKey }
    var localizedMessage: String { underlying.localizedMessage }
    var structuredFailure: LCStoreDecryptFailure { underlying.failure(detail: detail) }
}

enum LCFairPlayError: LCStoreDecryptLocalizedError, Sendable {
    case appGroupUnavailable
    case noWritableGroup
    case operationInProgress
    case systemFairPlayRejected(systemError: Int32, pagesRead: UInt64, pagesTotal: UInt64)
    case systemFairPlayNoContext
    case systemFairPlayHeuristicRejected
    case systemFairPlayUnsupported
    case systemFairPlayIO
    case duplicatePath
    case unsafePath
    case badSize
    case missingExecutable
    case missingLicense
    case unsupportedMachO
    case invalidMachO
    case invalidEncryptionRange
    case noEncryptedSlice
    case incompleteDecryption
    case bundleMismatch
    case redactionFailed
    case extractionFailed(String)
    case archiveFailed(String)
    case outputExists

    var errorDescription: String? {
        switch self {
        case .appGroupUnavailable:
            "This signed build does not have a usable App Group for iOS FairPlay staging."
        case .noWritableGroup:
            "No writable shared App Group is granted by the installed signing profile. FairPlay cannot stage licenses in a data container."
        case .operationInProgress:
            "Another IPA decryption is already running. Wait for it to finish, then try again."
        case .systemFairPlayRejected(let systemError, let pagesRead, let pagesTotal):
            "iOS denied the FairPlay remap (\(Self.systemErrorName(systemError)); pages=\(pagesRead)/\(pagesTotal)). The OS code is a generic denial and does not identify whether system account authorization, app ownership, device license context, or FairPlay's access policy for the staged license path caused it. Check that Settings → Apple Account → Media & Purchases uses the exact Apple Account that directly owns this app. If the app has never been installed and opened on this device, try that once before retrying. The encrypted original was preserved."
        case .systemFairPlayNoContext:
            "iOS could not create a FairPlay decryption context (ENOMEM). This does not prove an account or license problem; retry once, then verify the staging App Group and system account if it persists."
        case .systemFairPlayHeuristicRejected:
            "iOS returned decrypted-looking bytes, but they did not pass the plaintext plausibility check. No IPA was exported; the encrypted original was preserved."
        case .systemFairPlayUnsupported:
            "This iOS version or device does not expose the FairPlay remapping method required here."
        case .systemFairPlayIO:
            "iOS FairPlay could not read or write every encrypted page. No output IPA was exported."
        case .duplicatePath:
            "The IPA contains duplicate file paths."
        case .unsafePath:
            "The IPA contains a symbolic link that escapes its staged app bundle."
        case .badSize:
            "The IPA contains an invalid file size."
        case .missingExecutable:
            "The IPA does not contain a valid app executable."
        case .missingLicense:
            "The IPA is missing a FairPlay SINF license required by iOS."
        case .unsupportedMachO:
            "This Mach-O format is not supported."
        case .invalidMachO:
            "The Mach-O slice is invalid."
        case .invalidEncryptionRange:
            "The Mach-O encryption range is not supported by this device."
        case .noEncryptedSlice:
            "No encrypted ARM Mach-O slice was found."
        case .incompleteDecryption:
            "Encrypted ARM Mach-O slices remain; no IPA was exported."
        case .bundleMismatch:
            "The decrypted IPA bundle ID does not match the selected App Store app."
        case .redactionFailed:
            "Account data could not be removed from the IPA. No output was exported."
        case .extractionFailed(let detail): "Could not extract the IPA: \(detail)"
        case .archiveFailed(let detail): "Could not create the IPA: \(detail)"
        case .outputExists:
            "The output must be a different file."
        }
    }

    var localizationKey: String {
        switch self {
        case .appGroupUnavailable: "lc.store.decrypt.error.appGroup"
        case .noWritableGroup: "lc.store.decrypt.error.noWritableGroup"
        case .operationInProgress: "lc.store.decrypt.error.busy"
        case .systemFairPlayRejected: "lc.store.decrypt.error.systemRejected"
        case .systemFairPlayNoContext: "lc.store.decrypt.error.noContext"
        case .systemFairPlayHeuristicRejected: "lc.store.decrypt.error.heuristic"
        case .systemFairPlayUnsupported: "lc.store.decrypt.error.systemUnsupported"
        case .systemFairPlayIO: "lc.store.decrypt.error.systemIO"
        case .duplicatePath: "lc.store.decrypt.error.duplicatePath"
        case .unsafePath: "lc.store.decrypt.error.unsafePath"
        case .badSize: "lc.store.decrypt.error.badSize"
        case .missingExecutable: "lc.store.decrypt.error.missingExecutable"
        case .missingLicense: "lc.store.decrypt.error.missingLicense"
        case .unsupportedMachO: "lc.store.decrypt.error.unsupportedMachO"
        case .invalidMachO: "lc.store.decrypt.error.invalidMachO"
        case .invalidEncryptionRange: "lc.store.decrypt.error.encryptionRange"
        case .noEncryptedSlice: "lc.store.decrypt.error.noSlice"
        case .incompleteDecryption: "lc.store.decrypt.error.incomplete"
        case .bundleMismatch: "lc.store.decrypt.error.bundleMismatch"
        case .redactionFailed: "lc.store.decrypt.error.redaction"
        case .extractionFailed: "lc.store.decrypt.error.extraction"
        case .archiveFailed: "lc.store.decrypt.error.archive"
        case .outputExists: "lc.store.decrypt.error.outputExists"
        }
    }

    var localizedMessage: String {
        switch self {
        case .systemFairPlayRejected(let systemError, let pagesRead, let pagesTotal):
            "lc.store.decrypt.error.systemRejected %@ %@ %@".localizeWithFormat(
                Self.systemErrorName(systemError), String(pagesRead), String(pagesTotal)
            )
        default:
            localizationKey.loc
        }
    }

    /// Structured guidance that keeps uncertainty explicit. `technicalDetail`
    /// is set by the decrypt service and contains no account identifiers.
    func failure(detail: String? = nil) -> LCStoreDecryptFailure {
        switch self {
        case .systemFairPlayRejected:
            return LCStoreDecryptFailure(
                title: "lc.store.decrypt.failure.deniedTitle".loc,
                reason: localizedMessage,
                advice: "lc.store.decrypt.systemAccountHint".loc,
                isCertain: false,
                technicalDetail: detail
            )
        case .systemFairPlayNoContext:
            return LCStoreDecryptFailure(
                title: "lc.store.decrypt.failure.contextTitle".loc,
                reason: localizedMessage,
                advice: nil,
                isCertain: false,
                technicalDetail: detail
            )
        case .noWritableGroup, .appGroupUnavailable:
            return LCStoreDecryptFailure(
                title: "lc.store.decrypt.failure.groupTitle".loc,
                reason: localizedMessage,
                advice: "lc.store.decrypt.appGroupHint".loc,
                isCertain: true,
                technicalDetail: detail
            )
        default:
            return LCStoreDecryptFailure(
                title: "lc.store.decrypt.failure.genericTitle".loc,
                reason: localizedMessage,
                advice: nil,
                isCertain: true,
                technicalDetail: detail
            )
        }
    }

    var structuredFailure: LCStoreDecryptFailure { failure() }

    private static func systemErrorName(_ value: Int32) -> String {
        if value == EPERM { return "EPERM" }
        if value == EACCES { return "EACCES" }
        if value == ENOMEM { return "ENOMEM" }
        if value == EINVAL { return "EINVAL" }
        return "errno \(value)"
    }
}
