//  LCRemoteInstallError.swift
//  LiveContainerSwiftUI
//
//  Errors for the "Install on another iPhone" LAN/QR and approval layer.

import Foundation

enum LCRemoteInstallError: LocalizedError, Sendable {
    case invalidIPv4
    case nonPrivateIPv4
    case ownAddress
    case serverUnavailable
    case sessionExpired
    case approvalDenied
    case twoFactorCancelled

    var errorDescription: String? {
        switch self {
        case .invalidIPv4: "Enter a valid IPv4 address (for example 192.168.1.42)."
        case .nonPrivateIPv4: "That address is outside local private networks."
        case .ownAddress: "That is this iPhone's own address. Enter the other iPhone's LAN address."
        case .serverUnavailable: "Could not start the local pairing page. Check Local Network permission."
        case .sessionExpired: "The pairing session expired. Start a new one."
        case .approvalDenied: "Installation was not approved."
        case .twoFactorCancelled: "Two-factor verification was cancelled."
        }
    }

    var localizationKey: String {
        switch self {
        case .invalidIPv4: "lc.remote.install.error.invalidIP"
        case .nonPrivateIPv4: "lc.remote.install.error.nonPrivate"
        case .ownAddress: "lc.remote.install.error.ownIP"
        case .serverUnavailable: "lc.remote.install.error.server"
        case .sessionExpired: "lc.remote.install.error.expired"
        case .approvalDenied: "lc.remote.install.error.denied"
        case .twoFactorCancelled: "lc.remote.install.error.twoFactor"
        }
    }
}
