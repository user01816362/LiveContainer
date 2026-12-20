//  LCFairPlayError.swift
//  LiveContainerSwiftUI
//
//  SPDX-License-Identifier: GPL-3.0-only
//  Swift implementation derived from EthanArbuckle/fairplay-decrypt's core.py
//  and the Re13orn/IPA-Decrypt Swift port. Kept isolated from the rest of
//  LiveContainer so the credentialed Store session never mixes with
//  Self-Signer's Developer Portal session.

import Foundation

enum LCFairPlayError: LocalizedError, Sendable {
    case noCredential
    case duplicatePath
    case unsafePath
    case badSize
    case licenseTooLarge
    case missingExecutable
    case missingLicense
    case unsupportedLicense
    case credentialMismatch
    case unsupportedSUPF
    case unsupportedSUPP
    case missingPageKeys
    case unsupportedMachO
    case invalidMachO
    case invalidEncryptionRange
    case corruptCRC
    case aesFailed
    case noEncryptedSlice
    case incompleteDecryption
    case bundleMismatch
    case redactionFailed
    case extractionFailed(String)
    case archiveFailed(String)
    case outputExists

    var errorDescription: String? {
        switch self {
        case .noCredential: "Import a 16-byte FairPlay credential first."
        case .duplicatePath: "The IPA contains duplicate file paths."
        case .unsafePath: "The IPA contains an unsafe file path."
        case .badSize: "The IPA contains an invalid file size."
        case .licenseTooLarge: "A license or executable in the IPA is too large."
        case .missingExecutable: "The executable for an SC_Info record is missing."
        case .missingLicense: "The IPA has no supported SINF/SUPF license pair."
        case .unsupportedLicense: "This SINF license format is not supported."
        case .credentialMismatch: "The credential does not match this IPA's license."
        case .unsupportedSUPF: "This SUPF page-key format is not supported."
        case .unsupportedSUPP: "This SUPP page-key format is not supported."
        case .missingPageKeys: "The SUPF record is missing page keys."
        case .unsupportedMachO: "This Mach-O format is not supported."
        case .invalidMachO: "The Mach-O slice is invalid."
        case .invalidEncryptionRange: "The Mach-O encryption range is not supported."
        case .corruptCRC: "The IPA failed its CRC check."
        case .aesFailed: "AES processing failed."
        case .noEncryptedSlice: "No encrypted ARM Mach-O slice was found."
        case .incompleteDecryption: "Encrypted ARM Mach-O slices remain; no IPA was exported."
        case .bundleMismatch: "The decrypted IPA bundle ID does not match the selected App Store app."
        case .redactionFailed: "Account data could not be removed from the IPA. No output was exported."
        case .extractionFailed(let detail): "Could not extract the IPA: \(detail)"
        case .archiveFailed(let detail): "Could not create the IPA: \(detail)"
        case .outputExists: "The output must be a different file."
        }
    }

    var localizationKey: String {
        switch self {
        case .noCredential: "lc.store.decrypt.error.credential"
        case .duplicatePath: "lc.store.decrypt.error.duplicatePath"
        case .unsafePath: "lc.store.decrypt.error.unsafePath"
        case .badSize: "lc.store.decrypt.error.badSize"
        case .licenseTooLarge: "lc.store.decrypt.error.tooLarge"
        case .missingExecutable: "lc.store.decrypt.error.missingExecutable"
        case .missingLicense: "lc.store.decrypt.error.missingLicense"
        case .unsupportedLicense: "lc.store.decrypt.error.unsupportedLicense"
        case .credentialMismatch: "lc.store.decrypt.error.mismatch"
        case .unsupportedSUPF: "lc.store.decrypt.error.unsupportedSUPF"
        case .unsupportedSUPP: "lc.store.decrypt.error.unsupportedSUPP"
        case .missingPageKeys: "lc.store.decrypt.error.missingPageKeys"
        case .unsupportedMachO: "lc.store.decrypt.error.unsupportedMachO"
        case .invalidMachO: "lc.store.decrypt.error.invalidMachO"
        case .invalidEncryptionRange: "lc.store.decrypt.error.encryptionRange"
        case .corruptCRC: "lc.store.decrypt.error.crc"
        case .aesFailed: "lc.store.decrypt.error.aes"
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
