//  LCFairPlayError.swift
//  LiveContainerSwiftUI
//
//  Errors for the isolated system FairPlay and IPA staging flow.

import Foundation

enum LCFairPlayError: LocalizedError, Sendable {
    case appGroupUnavailable
    case operationInProgress
    case systemFairPlayRejected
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
        case .operationInProgress:
            "Another IPA decryption is already running. Wait for it to finish, then try again."
        case .systemFairPlayRejected:
            "iOS rejected the FairPlay request. Confirm the owning Apple Account is signed in under Media & Purchases and the installed profile grants a usable App Group. The system result does not identify which condition caused the rejection."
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
        case .extractionFailed(let detail):
            "Could not extract the IPA: \(detail)"
        case .archiveFailed(let detail):
            "Could not create the IPA: \(detail)"
        case .outputExists:
            "The output must be a different file."
        }
    }

    var localizationKey: String {
        switch self {
        case .appGroupUnavailable: "lc.store.decrypt.error.appGroup"
        case .operationInProgress: "lc.store.decrypt.error.busy"
        case .systemFairPlayRejected: "lc.store.decrypt.error.systemRejected"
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
}
