//
//  LCSelfSignerPortalService.swift
//  LiveContainerSwiftUI
//
//  Apple Developer Portal operations: certificates, App IDs, App Groups,
//  device registration, and provisioning profiles.
//

import Foundation
import SideSign
#if canImport(UIKit)
import UIKit
#endif

actor LCSelfSignerPortalService {
    static let shared = LCSelfSignerPortalService()

    private static let managedMachineName = "LiveContainer"

    private init() {}

    // MARK: - Certificates

    func fetchCertificates(
        team: SideSign.Team,
        session: SideSign.Session,
        accountID: String
    ) async throws -> [LCSignerCertificateRecord] {
        let portalCerts: [SideSign.X509Certificate]
        do {
            portalCerts = try await SideSign.DeveloperPortal.shared.fetchCertificates(for: team, session: session)
        } catch {
            throw LCSelfSignerError.portalError(
                LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
            )
        }

        let localSerial = Self.localCertificateSerial(accountID: accountID, teamID: team.identifier)

        return portalCerts.map { cert in
            let serial = Self.normalizedSerial(cert.serialNumber)
            let hasLocalKey = localSerial.map { $0 == serial } ?? false
            let machine = cert.machineName ?? ""
            let displayName = cert.displayName ?? cert.name
            let expiry = cert.notAfter

            return LCSignerCertificateRecord(
                serialNumber: cert.serialNumber,
                certificateID: cert.identifier,
                name: displayName.isEmpty ? "Apple Development" : displayName,
                machineName: machine,
                teamID: team.identifier,
                expirationDate: expiry,
                isLocalKeyAvailable: hasLocalKey,
                isXcodeManaged: Self.isXcodeManagedCertificate(cert)
            )
        }
    }

    func ensureLocalSigningIdentity(
        account: LCSignerAccountRecord,
        team: SideSign.Team,
        session: SideSign.Session,
        forceRegenerate: Bool = false
    ) async throws -> (p12Data: Data, password: String, serial: String, name: String, expiry: Date?) {
        let portalCerts: [SideSign.X509Certificate]
        do {
            portalCerts = try await SideSign.DeveloperPortal.shared.fetchCertificates(for: team, session: session)
        } catch {
            throw LCSelfSignerError.portalError(
                LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
            )
        }

        let now = Date()

        // 1. Reuse existing local signing identity if valid and still active on the portal.
        if !forceRegenerate,
           let local = LCSelfSignerKeychain.loadP12(accountID: account.id, teamID: team.identifier),
           let keyStore = try? SideSign.KeyStore(p12Data: local.data, password: local.password) {
            let localSerialNorm = Self.normalizedSerial(keyStore.certificate.serialNumber)
            if let matchingPortal = portalCerts.first(where: {
                Self.normalizedSerial($0.serialNumber) == localSerialNorm
            }) {
                let expiry = matchingPortal.notAfter ?? keyStore.certificate.notAfter
                let isUnexpired = expiry.map { $0 > now.addingTimeInterval(3600) } ?? true
                if isUnexpired {
                    let certName = matchingPortal.displayName ?? matchingPortal.name
                    return (
                        p12Data: local.data,
                        password: local.password,
                        serial: matchingPortal.serialNumber,
                        name: certName.isEmpty ? keyStore.certificate.name : certName,
                        expiry: expiry
                    )
                }
            }
        }

        // 2. If explicitly regenerating, revoke only a previous LiveContainer-managed cert (never Xcode).
        if forceRegenerate {
            let localSerialNorm = Self.localCertificateSerial(accountID: account.id, teamID: team.identifier)
            if let staleOwnCert = portalCerts.first(where: { cert in
                guard !Self.isXcodeManagedCertificate(cert) else { return false }
                if let localSerialNorm, Self.normalizedSerial(cert.serialNumber) == localSerialNorm {
                    return true
                }
                return Self.isLiveContainerManagedCertificate(cert)
            }) {
                _ = try? await SideSign.DeveloperPortal.shared.revokeCertificate(
                    staleOwnCert,
                    for: team,
                    session: session
                )
            }
        }

        // 3. Create a fresh development certificate via Apple Developer Portal.
        let keyStore: SideSign.KeyStore
        do {
            keyStore = try await SideSign.DeveloperPortal.shared.addCertificate(
                machineName: Self.managedMachineName,
                type: .development,
                to: team,
                session: session
            )
        } catch let addError where Self.isMaximumCertificatesError(addError) {
            // Only revoke a stale LiveContainer certificate — NEVER auto-revoke Xcode certificates.
            guard let staleLiveContainerCert = portalCerts.first(where: {
                Self.isLiveContainerManagedCertificate($0) && !Self.isXcodeManagedCertificate($0)
            }) else {
                throw LCSelfSignerError.portalError(
                    "Maximum development certificates reached for team \(team.name). LiveContainer never auto-revokes Xcode-managed certificates; revoke an unused certificate in Account Hub and try again."
                )
            }

            do {
                _ = try await SideSign.DeveloperPortal.shared.revokeCertificate(
                    staleLiveContainerCert,
                    for: team,
                    session: session
                )
                keyStore = try await SideSign.DeveloperPortal.shared.addCertificate(
                    machineName: Self.managedMachineName,
                    type: .development,
                    to: team,
                    session: session
                )
            } catch {
                throw LCSelfSignerError.portalError(
                    LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
                )
            }
        } catch {
            throw LCSelfSignerError.portalError(
                LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
            )
        }

        // 4. Export encrypted PKCS#12 and persist in host-only SelfSigner Keychain.
        let password = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let p12Data: Data
        do {
            p12Data = try keyStore.exportP12(password: password)
        } catch {
            throw LCSelfSignerError.signingFailed("Failed to export PKCS#12 identity: \(error.localizedDescription)")
        }

        // A guest install signs with a certificate that exists only for this run.
        // Saving it would leave their signing key in this iPhone's keychain with
        // no account to remove it later, so it stays in memory.
        if account.id != "guest" {
            guard LCSelfSignerKeychain.saveP12(p12Data, password: password, accountID: account.id, teamID: team.identifier) else {
                throw LCSelfSignerError.signingFailed("Failed to save signing certificate to host Keychain.")
            }
        }

        let cert = keyStore.certificate
        let certName = cert.displayName ?? cert.name
        return (
            p12Data: p12Data,
            password: password,
            serial: cert.serialNumber,
            name: certName.isEmpty ? "Apple Development" : certName,
            expiry: cert.notAfter
        )
    }

    func revokeCertificate(
        serial: String,
        team: SideSign.Team,
        session: SideSign.Session,
        accountID: String
    ) async throws {
        let targetNorm = Self.normalizedSerial(serial)
        let portalCerts: [SideSign.X509Certificate]
        do {
            portalCerts = try await SideSign.DeveloperPortal.shared.fetchCertificates(for: team, session: session)
        } catch {
            throw LCSelfSignerError.portalError(
                LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
            )
        }

        guard let targetCert = portalCerts.first(where: { Self.normalizedSerial($0.serialNumber) == targetNorm }) else {
            throw LCSelfSignerError.portalError("Certificate '\(serial)' was not found on team \(team.name).")
        }

        do {
            _ = try await SideSign.DeveloperPortal.shared.revokeCertificate(
                targetCert,
                for: team,
                session: session
            )
        } catch {
            throw LCSelfSignerError.portalError(
                LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
            )
        }

        if let localSerial = Self.localCertificateSerial(accountID: accountID, teamID: team.identifier),
           localSerial == targetNorm {
            LCSelfSignerKeychain.deleteP12(accountID: accountID, teamID: team.identifier)
        }
    }

    // MARK: - App IDs

    func fetchAppIDs(
        team: SideSign.Team,
        session: SideSign.Session
    ) async throws -> [LCSignerAppIDRecord] {
        let portalAppIDs: [SideSign.AppID]
        do {
            portalAppIDs = try await SideSign.DeveloperPortal.shared.fetchAppIDs(for: team, session: session)
        } catch {
            throw LCSelfSignerError.portalError(
                LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
            )
        }

        return portalAppIDs.map { appID in
            LCSignerAppIDRecord(
                appIDIdentifier: appID.identifier,
                name: appID.name,
                bundleIdentifier: appID.bundleIdentifier,
                expirationDate: appID.expirationDate
            )
        }
    }

    // MARK: - Device Registration

    func ensureDeviceRegistered(
        udid: String,
        deviceName: String,
        team: SideSign.Team,
        session: SideSign.Session,
        deviceModel: String? = nil
    ) async throws {
        let trimmedUDID = udid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUDID.isEmpty else {
            throw LCSelfSignerError.pairingFailed("Device UDID is missing.")
        }

        let devices: [SideSign.Device]
        do {
            devices = try await SideSign.DeveloperPortal.shared.fetchDevices(
                for: team,
                types: [.iPhone, .iPad],
                session: session
            )
        } catch {
            throw LCSelfSignerError.portalError(
                LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
            )
        }

        if devices.contains(where: { $0.identifier.caseInsensitiveCompare(trimmedUDID) == .orderedSame }) {
            return
        }

        let safeName = Self.sanitizedPortalName(deviceName, fallback: "LiveContainer Device")
        let deviceType = await Self.resolvedDeviceType(for: deviceModel)
        do {
            _ = try await SideSign.DeveloperPortal.shared.registerDevice(
                name: safeName,
                identifier: trimmedUDID,
                type: deviceType,
                team: team,
                session: session
            )
        } catch SideSign.DeveloperPortalError.deviceAlreadyRegistered {
            return
        } catch {
            throw LCSelfSignerError.portalError(
                LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
            )
        }
    }

    // MARK: - Provisioning Profiles

    func ensureProvisioningProfile(
        bundleID: String,
        appName: String,
        appGroupIDs: [String],
        team: SideSign.Team,
        session: SideSign.Session,
        deviceModel: String? = nil
    ) async throws -> SideSign.ProvisioningProfile {
        let cleanedBundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedBundleID.isEmpty else {
            throw LCSelfSignerError.portalError("Bundle identifier cannot be empty.")
        }

        let existingAppIDs: [SideSign.AppID]
        do {
            existingAppIDs = try await SideSign.DeveloperPortal.shared.fetchAppIDs(for: team, session: session)
        } catch {
            throw LCSelfSignerError.portalError(
                LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
            )
        }

        var resolvedAppID: SideSign.AppID
        if let matched = existingAppIDs.first(where: {
            $0.bundleIdentifier.caseInsensitiveCompare(cleanedBundleID) == .orderedSame
        }) {
            resolvedAppID = matched
        } else {
            let safeName = Self.sanitizedPortalName(appName, fallback: "LiveContainer App")
            do {
                resolvedAppID = try await SideSign.DeveloperPortal.shared.addAppID(
                    withName: safeName,
                    bundleIdentifier: cleanedBundleID,
                    team: team,
                    session: session
                )
            } catch {
                throw LCSelfSignerError.portalError(
                    LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
                )
            }
        }

        // Configure and assign requested App Groups when available.
        let cleanedGroupIDs = appGroupIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.hasPrefix("group.") }

        if !cleanedGroupIDs.isEmpty {
            resolvedAppID = await configureAppGroupsBestEffort(
                groupIdentifiers: cleanedGroupIDs,
                appID: resolvedAppID,
                team: team,
                session: session
            )
        }

        let deviceType = await Self.resolvedDeviceType(for: deviceModel)
        do {
            return try await SideSign.DeveloperPortal.shared.downloadProvisioningProfile(
                for: resolvedAppID,
                isTeamProfile: true,
                deviceType: deviceType,
                team: team,
                session: session
            )
        } catch {
            throw LCSelfSignerError.portalError(
                LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
            )
        }
    }

    // MARK: - Private Helpers

    private static func resolvedDeviceType(for deviceModel: String?) async -> SideSign.DeviceType {
        if let normalized = deviceModel?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           !normalized.isEmpty {
            if normalized.hasPrefix("ipad") {
                return .iPad
            }
            if normalized.hasPrefix("iphone") {
                return .iPhone
            }
        }
        #if canImport(UIKit)
        let isPad = await MainActor.run {
            UIDevice.current.userInterfaceIdiom == .pad
        }
        return isPad ? .iPad : .iPhone
        #else
        return .iPhone
        #endif
    }

    private func configureAppGroupsBestEffort(
        groupIdentifiers: [String],
        appID: SideSign.AppID,
        team: SideSign.Team,
        session: SideSign.Session
    ) async -> SideSign.AppID {
        var workingAppID = appID

        if workingAppID.features[.appGroups]?.lowercased() != "true" {
            var candidate = workingAppID
            candidate.features[.appGroups] = "true"
            if let updated = try? await SideSign.DeveloperPortal.shared.updateAppID(
                candidate,
                team: team,
                session: session
            ) {
                for (feature, value) in updated.features {
                    workingAppID.features[feature] = value
                }
            }
        }

        // Best-effort memory entitlements (Apple decides what each team may
        // enable). Each call is independent so one refusal doesn't block the
        // rest or the provisioning profile download.
        let memoryFeatures: [SideSign.Feature] = [
            .increasedMemoryLimit,
            .extendedVirtualAddressing,
            .increasedDebuggingMemoryLimit
        ]
        for feature in memoryFeatures where workingAppID.features[feature]?.lowercased() != "true" {
            var candidate = workingAppID
            candidate.features[feature] = "true"
            if let updated = try? await SideSign.DeveloperPortal.shared.updateAppID(
                candidate,
                team: team,
                session: session
            ) {
                for (returned, value) in updated.features {
                    workingAppID.features[returned] = value
                }
            }
        }

        guard var existingGroups = try? await SideSign.DeveloperPortal.shared.fetchAppGroups(
            for: team,
            session: session
        ) else {
            return workingAppID
        }

        var resolvedGroups: [SideSign.AppGroup] = []
        for groupID in groupIdentifiers {
            if let found = existingGroups.first(where: {
                $0.identifier.caseInsensitiveCompare(groupID) == .orderedSame
            }) {
                resolvedGroups.append(found)
                continue
            }

            let groupName = Self.sanitizedPortalName(groupID.replacingOccurrences(of: ".", with: " "), fallback: "LiveContainer Group")
            if let created = try? await SideSign.DeveloperPortal.shared.addAppGroup(
                name: groupName,
                groupIdentifier: groupID,
                team: team,
                session: session
            ) {
                existingGroups.append(created)
                resolvedGroups.append(created)
            }
        }

        guard !resolvedGroups.isEmpty else {
            return workingAppID
        }

        if let assigned = try? await SideSign.DeveloperPortal.shared.assignAppGroups(
            resolvedGroups,
            to: workingAppID,
            team: team,
            session: session
        ) {
            return assigned
        }

        return workingAppID
    }

    private static func isXcodeManagedCertificate(_ cert: SideSign.X509Certificate) -> Bool {
        let machine = (cert.machineName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerMachine = machine.lowercased()
        if lowerMachine.hasPrefix("xcode") || lowerMachine.contains("xcode") {
            return true
        }
        let display = (cert.displayName ?? cert.name).lowercased()
        if display.contains("xcode") {
            return true
        }
        if cert.isManaged == true && !isLiveContainerManagedCertificate(cert) {
            return true
        }
        return false
    }

    private static func isLiveContainerManagedCertificate(_ cert: SideSign.X509Certificate) -> Bool {
        let machine = (cert.machineName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return machine == managedMachineName.lowercased() || machine.hasPrefix("livecontainer")
    }

    static func isMaximumCertificatesError(_ error: Error) -> Bool {
        if case SideSign.DeveloperPortalError.tooManyCertificates = error {
            return true
        }
        if case SideSign.ServerError.underlyingError(let code, _) = error {
            return code == 7460 || code == 35
        }
        let desc = error.localizedDescription.lowercased()
        return desc.contains("maximum number of certificates")
            || desc.contains("maximum development certificates")
            || desc.contains("7460")
    }

    private static func localCertificateSerial(accountID: String, teamID: String) -> String? {
        guard let local = LCSelfSignerKeychain.loadP12(accountID: accountID, teamID: teamID),
              let keyStore = try? SideSign.KeyStore(p12Data: local.data, password: local.password) else {
            return nil
        }
        return normalizedSerial(keyStore.certificate.serialNumber)
    }

    private static func normalizedSerial(_ raw: String) -> String {
        let stripped = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "")
            .uppercased()
            .drop { $0 == "0" }
        return stripped.isEmpty ? "0" : String(stripped)
    }

    private static func sanitizedPortalName(_ raw: String, fallback: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(.whitespaces)
        let filteredScalars = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : " " }
        let collapsed = String(filteredScalars)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if collapsed.isEmpty {
            return fallback
        }
        return String(collapsed.prefix(48))
    }
}
