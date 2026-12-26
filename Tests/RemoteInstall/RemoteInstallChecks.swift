//  RemoteInstallChecks.swift
//  LiveContainer Tests
//
//  Standalone Swift 6 checks for LAN endpoint validation.
//
//  swiftc -swift-version 6 \
//    LiveContainerSwiftUI/Utilities/SelfSigner/RemoteInstall/LCRemoteInstallError.swift \
//    LiveContainerSwiftUI/Utilities/SelfSigner/RemoteInstall/LCRemoteInstallEndpointValidator.swift \
//    Tests/RemoteInstall/RemoteInstallChecks.swift -o "$checkdir/remote-install"

import Foundation

@main
enum RemoteInstallChecks {
    static func main() throws {
        for valid in ["192.168.1.42", "10.0.0.5", "172.16.4.9", " 172.31.255.254 "] {
            precondition((try? LCRemoteInstallEndpointValidator.normalizeAndValidate(valid)) != nil,
                         "Valid private IP rejected: \(valid)")
        }
        for invalid in ["example.com", "999.1.2.3", "192.168.1.1/24", "192.168.1.1:62078", ""] {
            do {
                _ = try LCRemoteInstallEndpointValidator.normalizeAndValidate(invalid)
                preconditionFailure("Invalid IP accepted: \(invalid)")
            } catch LCRemoteInstallError.invalidIPv4 { }
        }
        for nonPrivate in ["8.8.8.8", "127.0.0.1", "172.32.0.1", "192.169.0.1"] {
            do {
                _ = try LCRemoteInstallEndpointValidator.normalizeAndValidate(nonPrivate)
                preconditionFailure("Non-private IP accepted: \(nonPrivate)")
            } catch LCRemoteInstallError.nonPrivateIPv4 { }
        }
        if let own = LCRemoteInstallEndpointValidator.ownWiFiIPv4() {
            precondition(LCRemoteInstallEndpointValidator.isOwnAddress(own),
                         "Own Wi-Fi address was not recognized")
        }
        print("PASS remote install: private IPv4 validation, own-address detection")
    }
}
