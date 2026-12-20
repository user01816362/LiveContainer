//
//  LCAgentSignerTools.swift
//  LiveContainerSwiftUI
//
//  AI Agent tools (`account_manage` and `signer_manage`) for LiveContainer
//  SelfSigner account, certificate, pairing, loopback, sideloading, refresh,
//  and Device Tools (DDI + Location Simulation) workflows.
//

import Foundation

enum LCAgentSignerTools {
    /// Forbidden credential keys that must never be passed through AI tool calls.
    private static let forbiddenCredentialKeys: Set<String> = [
        "password",
        "apple_password",
        "pwd",
        "two_factor_code",
        "2fa_code",
        "2fa",
        "otp",
        "verification_code",
        "p12",
        "p12_data",
        "p12_base64",
        "p12_password",
        "private_key",
        "pairing_key",
        "pairing_data",
        "pairing_file_data",
        "session_token",
        "auth_token"
    ]

    private static let forbiddenAuthActions: Set<String> = [
        "sign_in",
        "signin",
        "login",
        "authenticate",
        "submit_2fa",
        "verify_2fa"
    ]

    // MARK: - Tool Definitions

    static let accountManageToolDefinition = LCAgentToolDefinition(
        name: "account_manage",
        description: "Inspect and manage LiveContainer SelfSigner Apple Accounts, teams, certificates, App IDs, pairing/loopback diagnostics, and SelfSigner configuration. Never accepts passwords, 2FA codes, raw PKCS#12 bytes, or pairing private keys — use action='open_sign_in' to present the native iOS Sign-In sheet. Destructive actions ('revoke_certificate', 'remove_account', 'remove_pairing_file') require confirm=true.",
        inputSchema: schema(
            properties: [
                "action": enumProp(
                    [
                        "status",
                        "list_accounts",
                        "list_app_ids",
                        "list_certificates",
                        "diagnose",
                        "get_config",
                        "switch_account",
                        "select_team",
                        "sync_jitless_cert",
                        "update_config",
                        "open_hub",
                        "open_sign_in",
                        "export_loopback_conf",
                        "revoke_certificate",
                        "remove_account",
                        "remove_pairing_file"
                    ],
                    "Account, certificate, pairing, or SelfSigner settings action to perform."
                ),
                "account_id": prop("string", "Account ID or Apple ID email (for 'switch_account', 'select_team', or 'remove_account')."),
                "team_id": prop("string", "Apple Developer Team ID (for 'select_team')."),
                "serial": prop("string", "Certificate serial number to revoke (for 'revoke_certificate')."),
                "force_regenerate": prop("boolean", "Force generating a fresh LiveContainer signing certificate (for 'sync_jitless_cert'; never revokes Xcode certificates)."),
                "refresh_remote": prop("boolean", "If true on 'list_certificates' or 'list_app_ids', fetches fresh metadata from Apple Developer Portal first."),
                "section": enumProp(
                    ["overview", "accounts", "certificates", "app_ids", "pairing", "location", "ddi", "device_tools"],
                    "Optional SelfSigner Hub tab to open (for 'open_hub')."
                ),
                "auto_sync_jitless_certificate": prop("boolean", "Auto-sync signing certificate to LiveContainer host Keychain ('update_config')."),
                "auto_refresh_reminders_enabled": prop("boolean", "Enable local expiry reminder notifications ('update_config')."),
                "reminder_lead_hours": prop("integer", "Hours before expiration to schedule reminder notifications, clamped 1...168 ('update_config')."),
                "anisette_strategy": enumProp(
                    ["smart_hybrid", "remote_only", "oda_first"],
                    "Anisette provider strategy ('update_config')."
                ),
                "custom_anisette_url": prop("string", "Optional custom Anisette v3 server URL ('update_config'; '' clears)."),
                "prefer_profile_only_refresh": prop("boolean", "Prefer fast profile-only refresh when certificate serial matches ('update_config')."),
                "reuse_main_app_id_when_possible": prop("boolean", "Reuse LiveContainer's running bundle ID when sideloading ('update_config')."),
                "strip_watch_apps_on_sign": prop("boolean", "Strip Watch app bundles when signing IPAs ('update_config')."),
                "confirm": prop("boolean", "Must be explicitly true for destructive actions ('revoke_certificate', 'remove_account', 'remove_pairing_file').")
            ],
            required: ["action"]
        ),
        executionMode: .serialMutating,
        group: .selfSigner,
        deferLoading: true
    )

    static let signerManageToolDefinition = LCAgentToolDefinition(
        name: "signer_manage",
        description: "Manage sideloaded apps, 2-phase VPN-split refreshing, IPA sideloading, Developer Disk Image (Cryptex1 DDI) mounting, and GPS Location Simulation via LiveContainer SelfSigner. Destructive 'uninstall_sideloaded' requires confirm=true.",
        inputSchema: schema(
            properties: [
                "action": enumProp(
                    [
                        "list_sideloaded",
                        "refresh_status",
                        "device_tools_status",
                        "refresh_self",
                        "refresh_all",
                        "refresh_app",
                        "sideload_ipa",
                        "mount_ddi",
                        "set_location",
                        "clear_location",
                        "uninstall_sideloaded"
                    ],
                    "Sideloading, refresh, or Device Tools action to perform."
                ),
                "bundle_id": prop("string", "Signed or original bundle identifier (for 'refresh_app' or 'uninstall_sideloaded')."),
                "path": prop("string", "Local IPA path within Documents/, StudioProjects/, AppGroup/, or tmp/ (for 'sideload_ipa')."),
                "latitude": prop("number", "GPS latitude in degrees -90...90 (for 'set_location')."),
                "longitude": prop("number", "GPS longitude in degrees -180...180 (for 'set_location')."),
                "label": prop("string", "Optional display label for the simulated location (for 'set_location')."),
                "saved_location": prop("string", "Optional saved location name or UUID from LCLocationStore (for 'set_location' instead of explicit latitude/longitude)."),
                "preset": prop("string", "Backward-compatible alias for 'saved_location' (matches a saved location name or UUID from LCLocationStore)."),
                "confirm": prop("boolean", "Must be explicitly true for destructive 'uninstall_sideloaded'.")
            ],
            required: ["action"]
        ),
        executionMode: .serialMutating,
        group: .selfSigner,
        deferLoading: true
    )

    static var toolDefinitions: [LCAgentToolDefinition] {
        [accountManageToolDefinition, signerManageToolDefinition]
    }

    // MARK: - Execution Dispatcher

    static func execute(
        toolCall: LCAgentToolCall,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> LCAgentToolExecutionOutcome? {
        guard toolCall.name == "account_manage" || toolCall.name == "signer_manage" else {
            return nil
        }

        let args = toolCall.decodedArguments() ?? [:]

        // Hard Security Guardrail: reject any credential/secret arguments immediately.
        if let blockedOutcome = await enforceCredentialGuardrail(args: args) {
            return blockedOutcome
        }

        switch toolCall.name {
        case "account_manage":
            return await executeAccountManage(args: args)
        case "signer_manage":
            return await executeSignerManage(args: args, progressHandler: progressHandler)
        default:
            return nil
        }
    }

    // MARK: - Security Guardrail

    private static func enforceCredentialGuardrail(
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome? {
        let loweredKeys = Set(args.keys.map { $0.lowercased() })
        let matchedSecretKeys = loweredKeys.intersection(forbiddenCredentialKeys)
        let action = trimmedArg(args, "action").lowercased()

        if !matchedSecretKeys.isEmpty || forbiddenAuthActions.contains(action) {
            await MainActor.run {
                let manager = LCSelfSignerManager.shared
                manager.isHubPresented = true
                manager.activeHubSection = .accounts
                manager.isSignInSheetPresented = true
            }
            return errorOutcome(
                "Security policy: Apple Account passwords, 2FA codes, PKCS#12 certificates, and pairing private keys are never accepted through AI tool calls. I have opened the native iOS Sign-In sheet so the user can enter credentials directly and securely."
            )
        }
        return nil
    }

    // MARK: - `account_manage` Actions

    private static func executeAccountManage(
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action'.")
        }

        switch action {
        case "status":
            return await handleAccountStatus()
        case "list_accounts":
            return await handleListAccounts()
        case "list_certificates":
            return await handleListCertificates(args: args)
        case "list_app_ids":
            return await handleListAppIDs(args: args)
        case "diagnose":
            return await handleDiagnose()
        case "get_config":
            return await handleGetConfig()
        case "switch_account":
            return await handleSwitchAccount(args: args)
        case "select_team":
            return await handleSelectTeam(args: args)
        case "sync_jitless_cert":
            return await handleSyncJITLessCert(args: args)
        case "update_config":
            return await handleUpdateConfig(args: args)
        case "open_hub":
            return await handleOpenHub(args: args)
        case "open_sign_in":
            return await handleOpenSignIn()
        case "export_loopback_conf":
            return await handleExportLoopbackConf()
        case "revoke_certificate":
            return await handleRevokeCertificate(args: args)
        case "remove_account":
            return await handleRemoveAccount(args: args)
        case "remove_pairing_file":
            return await handleRemovePairingFile(args: args)
        default:
            return errorOutcome(
                "Unknown account_manage action '\(action)'. Allowed: status, list_accounts, list_app_ids, list_certificates, diagnose, get_config, switch_account, select_team, sync_jitless_cert, update_config, open_hub, open_sign_in, export_loopback_conf, revoke_certificate, remove_account, remove_pairing_file."
            )
        }
    }

    private static func handleAccountStatus() async -> LCAgentToolExecutionOutcome {
        await MainActor.run {
            let manager = LCSelfSignerManager.shared
            let hostCert = manager.hostCertificateSummary
            var dict: [String: Any] = [
                "health": manager.health.rawValue,
                "account_count": manager.accounts.count,
                "active_account_id": manager.activeAccount?.id ?? "",
                "active_apple_id": manager.activeAccount?.appleID ?? "",
                "active_team_id": manager.activeAccount?.selectedTeamID ?? "",
                "active_team_name": manager.activeAccount?.selectedTeam?.name ?? "",
                "is_paid_team": manager.activeAccount?.isPaidTeam ?? false,
                "sideloaded_count": manager.sideloadedApps.count,
                "expiring_soon_count": manager.expiringSoonApps.count,
                "is_busy": manager.isBusy,
                "busy_message": manager.busyMessage,
                "last_error": manager.lastError ?? "",
                "last_notice": manager.lastNotice ?? "",
                "host_certificate": [
                    "present": hostCert.present,
                    "team_id": hostCert.teamID ?? "",
                    "expires_at": hostCert.expiresAt.map(formatISO8601) ?? ""
                ],
                "pairing": serializePairingStatus(manager.pairingStatus)
            ]
            if let active = manager.activeAccount {
                dict["active_certificate_serial"] = active.activeCertificateSerial ?? ""
                dict["active_certificate_expiry"] = active.activeCertificateExpiry.map(formatISO8601) ?? ""
            }
            return jsonOutcome(dict)
        }
    }

    private static func handleListAccounts() async -> LCAgentToolExecutionOutcome {
        await MainActor.run {
            let manager = LCSelfSignerManager.shared
            let items: [[String: Any]] = manager.accounts.map { account in
                let teams: [[String: Any]] = account.teams.map { team in
                    [
                        "team_id": team.teamID,
                        "name": team.name,
                        "kind": team.kind.rawValue,
                        "is_paid": team.kind.isPaid,
                        "is_selected": team.teamID == account.selectedTeamID
                    ]
                }
                return [
                    "id": account.id,
                    "apple_id": account.appleID,
                    "display_name": account.displayName,
                    "selected_team_id": account.selectedTeamID,
                    "is_active": account.id == manager.activeAccount?.id,
                    "has_local_p12": LCSelfSignerKeychain.loadP12(accountID: account.id, teamID: account.selectedTeamID) != nil,
                    "active_certificate_serial": account.activeCertificateSerial ?? "",
                    "active_certificate_expiry": account.activeCertificateExpiry.map(formatISO8601) ?? "",
                    "last_signed_in_at": formatISO8601(account.lastSignedInAt),
                    "last_refreshed_at": account.lastRefreshedAt.map(formatISO8601) ?? "",
                    "teams": teams
                ]
            }
            return jsonOutcome([
                "active_account_id": manager.activeAccount?.id ?? "",
                "count": items.count,
                "accounts": items
            ])
        }
    }

    private static func handleListCertificates(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let refreshRemote = args["refresh_remote"]?.boolValue ?? false
        if refreshRemote {
            do {
                try await LCSelfSignerManager.shared.reloadPortalMetadata()
            } catch {
                return errorOutcome("Failed to refresh certificates from Apple Developer Portal: \(error.localizedDescription)")
            }
        }

        return await MainActor.run {
            let manager = LCSelfSignerManager.shared
            let items: [[String: Any]] = manager.certificates.map { cert in
                [
                    "serial_number": cert.serialNumber,
                    "certificate_id": cert.certificateID ?? "",
                    "name": cert.name,
                    "machine_name": cert.machineName,
                    "team_id": cert.teamID,
                    "expiration_date": cert.expirationDate.map(formatISO8601) ?? "",
                    "is_local_key_available": cert.isLocalKeyAvailable,
                    "is_xcode_managed": cert.isXcodeManaged
                ]
            }
            return jsonOutcome([
                "team_id": manager.activeAccount?.selectedTeamID ?? "",
                "count": items.count,
                "certificates": items
            ])
        }
    }

    private static func handleListAppIDs(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let refreshRemote = args["refresh_remote"]?.boolValue ?? false
        if refreshRemote {
            do {
                try await LCSelfSignerManager.shared.reloadPortalMetadata()
            } catch {
                return errorOutcome("Failed to refresh App IDs from Apple Developer Portal: \(error.localizedDescription)")
            }
        }

        return await MainActor.run {
            let manager = LCSelfSignerManager.shared
            let items: [[String: Any]] = manager.appIDs.map { appID in
                [
                    "app_id_identifier": appID.appIDIdentifier,
                    "name": appID.name,
                    "bundle_identifier": appID.bundleIdentifier,
                    "expiration_date": appID.expirationDate.map(formatISO8601) ?? "",
                    "is_wildcard": appID.isWildcard
                ]
            }
            return jsonOutcome([
                "team_id": manager.activeAccount?.selectedTeamID ?? "",
                "count": items.count,
                "app_ids": items
            ])
        }
    }

    private static func handleDiagnose() async -> LCAgentToolExecutionOutcome {
        await LCSelfSignerManager.shared.refreshDiagnostics()

        return await MainActor.run {
            let manager = LCSelfSignerManager.shared
            let wg = LCSelfSignerWireGuardServer.shared
            let hostCert = manager.hostCertificateSummary

            var issues: [String] = []
            if manager.activeAccount == nil {
                issues.append("No Apple Account is signed in.")
            }
            if !manager.pairingStatus.isPaired {
                issues.append("No device pairing record (.rppairing) is stored.")
            }
            if manager.pairingStatus.isCellularOnly {
                issues.append("Device is on cellular-only data without Wi-Fi; local pairing tunnels require Wi-Fi.")
            }
            if manager.pairingStatus.wireGuardPortOccupiedByOtherApp {
                issues.append("UDP 127.0.0.1:51820 is occupied by another app.")
            }
            if !manager.pairingStatus.loopbackActive {
                issues.append("Loopback VPN (10.7.0.1) is not responding to TCP reflection probe.")
            }
            if manager.pairingStatus.developerModeEnabled == false {
                issues.append("iOS Developer Mode appears to be disabled.")
            }
            if !hostCert.present {
                issues.append("LiveContainer host Keychain does not have a synced signing certificate.")
            }

            return jsonOutcome([
                "health": manager.health.rawValue,
                "pairing": serializePairingStatus(manager.pairingStatus),
                "wireguard_reflector": [
                    "is_running": wg.isRunning,
                    "port_occupied_by_other_app": wg.isPortOccupiedByOtherApp,
                    "reflected_packet_count": wg.reflectedPacketCount
                ],
                "host_certificate": [
                    "present": hostCert.present,
                    "team_id": hostCert.teamID ?? "",
                    "expires_at": hostCert.expiresAt.map(formatISO8601) ?? ""
                ],
                "issues": issues
            ])
        }
    }

    private static func handleGetConfig() async -> LCAgentToolExecutionOutcome {
        await MainActor.run {
            let s = LCSelfSignerManager.shared.settings
            return jsonOutcome([
                "auto_sync_jitless_certificate": s.autoSyncJITLessCertificate,
                "auto_refresh_reminders_enabled": s.autoRefreshRemindersEnabled,
                "reminder_lead_hours": s.reminderLeadHours,
                "anisette_strategy": s.anisetteStrategy.rawValue,
                "custom_anisette_url": s.customAnisetteURL,
                "prefer_profile_only_refresh": s.preferProfileOnlyRefresh,
                "reuse_main_app_id_when_possible": s.reuseMainAppIDWhenPossible,
                "strip_watch_apps_on_sign": s.stripWatchAppsOnSign,
                "last_working_anisette_url": s.lastWorkingAnisetteURL ?? ""
            ])
        }
    }

    private static func handleSwitchAccount(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let accountID = trimmedArg(args, "account_id")
        guard !accountID.isEmpty else {
            return errorOutcome("Missing required parameter 'account_id'.")
        }

        let result: (ok: Bool, message: String) = await MainActor.run {
            let manager = LCSelfSignerManager.shared
            let exists = manager.accounts.contains {
                $0.id.caseInsensitiveCompare(accountID) == .orderedSame
                    || $0.appleID.caseInsensitiveCompare(accountID) == .orderedSame
            }
            guard exists else {
                return (false, "Account '\(accountID)' was not found.")
            }
            manager.switchAccount(id: accountID)
            return (true, manager.lastNotice ?? "Switched active account.")
        }

        return result.ok
            ? LCAgentToolExecutionOutcome(content: scrub(result.message))
            : errorOutcome(result.message)
    }

    private static func handleSelectTeam(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let teamID = trimmedArg(args, "team_id")
        guard !teamID.isEmpty else {
            return errorOutcome("Missing required parameter 'team_id'.")
        }
        let accountID = trimmedArg(args, "account_id")
        let resolvedAccountID: String? = accountID.isEmpty ? nil : accountID

        let result: (ok: Bool, message: String) = await MainActor.run {
            let manager = LCSelfSignerManager.shared
            manager.lastError = nil
            manager.selectTeam(teamID: teamID, forAccountID: resolvedAccountID)
            if let err = manager.lastError {
                return (false, err)
            }
            return (true, manager.lastNotice ?? "Selected team \(teamID).")
        }

        return result.ok
            ? LCAgentToolExecutionOutcome(content: scrub(result.message))
            : errorOutcome(result.message)
    }

    private static func handleSyncJITLessCert(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let forceRegenerate = args["force_regenerate"]?.boolValue ?? false
        do {
            let message = try await LCSelfSignerManager.shared.syncJITLessCertificateNow(
                forceRegenerate: forceRegenerate
            )
            return LCAgentToolExecutionOutcome(content: scrub(message))
        } catch {
            return errorOutcome("Failed to sync signing certificate: \(error.localizedDescription)")
        }
    }

    private static func handleUpdateConfig(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        var changes: [String] = []
        var errors: [String] = []

        var parsedAutoSync: Bool?
        if let val = args["auto_sync_jitless_certificate"] {
            if let b = val.boolValue { parsedAutoSync = b } else { errors.append("auto_sync_jitless_certificate: expected boolean.") }
        }
        var parsedReminders: Bool?
        if let val = args["auto_refresh_reminders_enabled"] {
            if let b = val.boolValue { parsedReminders = b } else { errors.append("auto_refresh_reminders_enabled: expected boolean.") }
        }
        var parsedLeadHours: Int?
        if let val = args["reminder_lead_hours"] {
            if let i = val.intValue { parsedLeadHours = max(1, min(168, i)) } else { errors.append("reminder_lead_hours: expected integer (1...168).") }
        }
        var parsedStrategy: LCAnisetteStrategy?
        if let val = args["anisette_strategy"] {
            if let raw = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               let strategy = LCAnisetteStrategy(rawValue: raw) {
                parsedStrategy = strategy
            } else {
                errors.append("anisette_strategy: expected 'smart_hybrid', 'remote_only', or 'oda_first'.")
            }
        }
        var parsedCustomURL: String?
        if let val = args["custom_anisette_url"] {
            if let raw = val.stringValue {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    parsedCustomURL = ""
                } else if let url = URL(string: trimmed.contains("://") ? trimmed : "https://\(trimmed)"),
                          let scheme = url.scheme?.lowercased(),
                          (scheme == "https" || scheme == "http"),
                          url.host(percentEncoded: false) != nil {
                    parsedCustomURL = url.absoluteString
                } else {
                    errors.append("custom_anisette_url: invalid HTTP/HTTPS URL '\(trimmed)'.")
                }
            } else {
                errors.append("custom_anisette_url: expected string.")
            }
        }
        var parsedProfileOnly: Bool?
        if let val = args["prefer_profile_only_refresh"] {
            if let b = val.boolValue { parsedProfileOnly = b } else { errors.append("prefer_profile_only_refresh: expected boolean.") }
        }
        var parsedReuseMainID: Bool?
        if let val = args["reuse_main_app_id_when_possible"] {
            if let b = val.boolValue { parsedReuseMainID = b } else { errors.append("reuse_main_app_id_when_possible: expected boolean.") }
        }
        var parsedStripWatch: Bool?
        if let val = args["strip_watch_apps_on_sign"] {
            if let b = val.boolValue { parsedStripWatch = b } else { errors.append("strip_watch_apps_on_sign: expected boolean.") }
        }

        if !errors.isEmpty {
            return errorOutcome("SelfSigner config update rejected:\n" + errors.map { "- \($0)" }.joined(separator: "\n"))
        }

        let autoSync = parsedAutoSync
        let reminders = parsedReminders
        let leadHours = parsedLeadHours
        let strategy = parsedStrategy
        let customURL = parsedCustomURL
        let profileOnly = parsedProfileOnly
        let reuseMainID = parsedReuseMainID
        let stripWatch = parsedStripWatch

        let appliedChanges: [String] = await MainActor.run {
            var localChanges: [String] = []
            LCSelfSignerManager.shared.updateSettings { s in
                if let autoSync {
                    localChanges.append("auto_sync_jitless_certificate: \(s.autoSyncJITLessCertificate) -> \(autoSync)")
                    s.autoSyncJITLessCertificate = autoSync
                }
                if let reminders {
                    localChanges.append("auto_refresh_reminders_enabled: \(s.autoRefreshRemindersEnabled) -> \(reminders)")
                    s.autoRefreshRemindersEnabled = reminders
                }
                if let leadHours {
                    localChanges.append("reminder_lead_hours: \(s.reminderLeadHours) -> \(leadHours)")
                    s.reminderLeadHours = leadHours
                }
                if let strategy {
                    localChanges.append("anisette_strategy: \(s.anisetteStrategy.rawValue) -> \(strategy.rawValue)")
                    s.anisetteStrategy = strategy
                }
                if let customURL {
                    localChanges.append("custom_anisette_url: '\(s.customAnisetteURL)' -> '\(customURL)'")
                    s.customAnisetteURL = customURL
                }
                if let profileOnly {
                    localChanges.append("prefer_profile_only_refresh: \(s.preferProfileOnlyRefresh) -> \(profileOnly)")
                    s.preferProfileOnlyRefresh = profileOnly
                }
                if let reuseMainID {
                    localChanges.append("reuse_main_app_id_when_possible: \(s.reuseMainAppIDWhenPossible) -> \(reuseMainID)")
                    s.reuseMainAppIDWhenPossible = reuseMainID
                }
                if let stripWatch {
                    localChanges.append("strip_watch_apps_on_sign: \(s.stripWatchAppsOnSign) -> \(stripWatch)")
                    s.stripWatchAppsOnSign = stripWatch
                }
            }
            return localChanges
        }

        changes = appliedChanges
        guard !changes.isEmpty else {
            return errorOutcome("Provide at least one SelfSigner configuration field to update.")
        }

        return LCAgentToolExecutionOutcome(
            content: scrub("Updated SelfSigner configuration:\n" + changes.map { "- \($0)" }.joined(separator: "\n"))
        )
    }

    private static func handleOpenHub(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let rawSection = trimmedArg(args, "section").lowercased()
        let resolvedSection: LCSelfSignerManager.HubSection
        switch rawSection {
        case "", "overview": resolvedSection = .overview
        case "accounts": resolvedSection = .accounts
        case "certificates": resolvedSection = .certificates
        case "app_ids", "appids": resolvedSection = .appIDs
        case "pairing": resolvedSection = .pairing
        case "location", "location_simulation", "locationsimulation", "device_tools", "devicetools":
            resolvedSection = .locationSimulation
        case "ddi", "developer_disk_image", "developerdiskimage":
            resolvedSection = .developerDiskImage
        default:
            return errorOutcome("Unknown hub section '\(rawSection)'. Allowed: overview, accounts, certificates, app_ids, pairing, location, ddi, device_tools.")
        }

        await MainActor.run {
            let manager = LCSelfSignerManager.shared
            manager.activeHubSection = resolvedSection
            manager.isHubPresented = true
        }
        return LCAgentToolExecutionOutcome(content: "Opened SelfSigner Hub (\(resolvedSection.rawValue)).")
    }

    private static func handleOpenSignIn() async -> LCAgentToolExecutionOutcome {
        await MainActor.run {
            let manager = LCSelfSignerManager.shared
            manager.activeHubSection = .accounts
            manager.isHubPresented = true
            manager.isSignInSheetPresented = true
        }
        return LCAgentToolExecutionOutcome(
            content: "Opened the native Apple Account Sign-In sheet. Please enter your Apple Account email, password, and any 2FA code directly in the native sheet."
        )
    }

    private static func handleExportLoopbackConf() async -> LCAgentToolExecutionOutcome {
        do {
            let fileURL = try await MainActor.run {
                try LCSelfSignerManager.shared.exportLoopbackConfigFile()
            }
            return jsonOutcome([
                "ok": true,
                "path": fileURL.path,
                "filename": fileURL.lastPathComponent,
                "endpoint": "\(LCSelfSignerWireGuardServer.listenHost):\(LCSelfSignerWireGuardServer.listenPort)",
                "target_ip": LCSelfSignerWireGuardServer.loopbackTargetIP
            ])
        } catch {
            return errorOutcome("Failed to export Loopback.conf: \(error.localizedDescription)")
        }
    }

    private static func handleRevokeCertificate(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("Destructive action 'revoke_certificate' requires confirm=true.")
        }
        let serial = trimmedArg(args, "serial")
        guard !serial.isEmpty else {
            return errorOutcome("Missing required parameter 'serial'.")
        }

        do {
            try await LCSelfSignerManager.shared.revokeCertificate(serial: serial)
            return LCAgentToolExecutionOutcome(content: scrub("Revoked certificate '\(serial)'."))
        } catch {
            return errorOutcome("Failed to revoke certificate '\(serial)': \(error.localizedDescription)")
        }
    }

    private static func handleRemoveAccount(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("Destructive action 'remove_account' requires confirm=true.")
        }
        let accountID = trimmedArg(args, "account_id")
        guard !accountID.isEmpty else {
            return errorOutcome("Missing required parameter 'account_id'.")
        }

        let found: Bool = await MainActor.run {
            let manager = LCSelfSignerManager.shared
            let exists = manager.accounts.contains {
                $0.id.caseInsensitiveCompare(accountID) == .orderedSame
                    || $0.appleID.caseInsensitiveCompare(accountID) == .orderedSame
            }
            if exists {
                manager.removeAccount(id: accountID)
            }
            return exists
        }
        guard found else {
            return errorOutcome("Account '\(accountID)' was not found.")
        }
        return LCAgentToolExecutionOutcome(content: scrub("Removed account '\(accountID)' and deleted its Keychain secrets."))
    }

    private static func handleRemovePairingFile(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("Destructive action 'remove_pairing_file' requires confirm=true.")
        }
        await MainActor.run {
            LCSelfSignerManager.shared.removePairingFiles()
        }
        return LCAgentToolExecutionOutcome(content: "Removed stored pairing files from host Keychain.")
    }

    // MARK: - `signer_manage` Actions

    private static func executeSignerManage(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action'.")
        }

        switch action {
        case "list_sideloaded":
            return await handleListSideloaded()
        case "refresh_status":
            return await handleRefreshStatus()
        case "device_tools_status":
            return await handleDeviceToolsStatus()
        case "refresh_self":
            return await handleRefreshSelf(progressHandler: progressHandler)
        case "refresh_all":
            return await handleRefreshAll(progressHandler: progressHandler)
        case "refresh_app":
            return await handleRefreshApp(args: args, progressHandler: progressHandler)
        case "sideload_ipa":
            return await handleSideloadIPA(args: args, progressHandler: progressHandler)
        case "mount_ddi":
            return await handleMountDDI()
        case "set_location":
            return await handleSetLocation(args: args)
        case "clear_location":
            return await handleClearLocation()
        case "uninstall_sideloaded":
            return await handleUninstallSideloaded(args: args)
        default:
            return errorOutcome(
                "Unknown signer_manage action '\(action)'. Allowed: list_sideloaded, refresh_status, device_tools_status, refresh_self, refresh_all, refresh_app, sideload_ipa, mount_ddi, set_location, clear_location, uninstall_sideloaded."
            )
        }
    }

    private static func handleListSideloaded() async -> LCAgentToolExecutionOutcome {
        await MainActor.run {
            let apps = LCSelfSignerManager.shared.sideloadedApps
            return jsonOutcome([
                "count": apps.count,
                "apps": apps.map(serializeSideloadedApp)
            ])
        }
    }

    private static func handleRefreshStatus() async -> LCAgentToolExecutionOutcome {
        await MainActor.run {
            let manager = LCSelfSignerManager.shared
            return jsonOutcome([
                "health": manager.health.rawValue,
                "is_busy": manager.isBusy,
                "busy_message": manager.busyMessage,
                "busy_progress": manager.busyProgress,
                "total_tracked_apps": manager.sideloadedApps.count,
                "expiring_soon_count": manager.expiringSoonApps.count,
                "expiring_soon": manager.expiringSoonApps.map(serializeSideloadedApp),
                "last_error": manager.lastError ?? "",
                "last_notice": manager.lastNotice ?? ""
            ])
        }
    }

    private static func handleDeviceToolsStatus() async -> LCAgentToolExecutionOutcome {
        await LCSelfSignerManager.shared.refreshDeviceToolsStatus()
        let (status, savedLocations) = await MainActor.run {
            (LCSelfSignerManager.shared.deviceToolsStatus, LCLocationStore.shared.savedLocations)
        }
        var payload = serializeDeviceToolsStatus(status)
        payload["saved_locations"] = savedLocations.map { location -> [String: Any] in
            [
                "id": location.id.uuidString,
                "name": location.name,
                "subtitle": location.subtitle,
                "latitude": location.latitude,
                "longitude": location.longitude,
                "is_favorite": location.isFavorite
            ]
        }
        return jsonOutcome(payload)
    }

    private static func handleRefreshSelf(
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        do {
            let summary = try await LCSelfSignerManager.shared.refreshSelf { frac, msg in
                if let progressHandler {
                    Task { @MainActor in
                        progressHandler("Refresh LiveContainer (\(Int(frac * 100))%)", msg)
                    }
                }
            }
            return jsonOutcome(serializeRefreshSummary(summary))
        } catch {
            return errorOutcome("Failed to refresh LiveContainer: \(error.localizedDescription)")
        }
    }

    private static func handleRefreshAll(
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        do {
            let summary = try await LCSelfSignerManager.shared.refreshAll { frac, msg in
                if let progressHandler {
                    Task { @MainActor in
                        progressHandler("Refresh All (\(Int(frac * 100))%)", msg)
                    }
                }
            }
            return jsonOutcome(serializeRefreshSummary(summary))
        } catch {
            return errorOutcome("Failed to refresh sideloaded apps: \(error.localizedDescription)")
        }
    }

    private static func handleRefreshApp(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let bundleID = trimmedArg(args, "bundle_id")
        guard !bundleID.isEmpty else {
            return errorOutcome("Missing required parameter 'bundle_id'.")
        }

        do {
            let summary = try await LCSelfSignerManager.shared.refreshApp(bundleID: bundleID) { frac, msg in
                if let progressHandler {
                    Task { @MainActor in
                        progressHandler("Refresh \(bundleID) (\(Int(frac * 100))%)", msg)
                    }
                }
            }
            return jsonOutcome(serializeRefreshSummary(summary))
        } catch {
            return errorOutcome("Failed to refresh '\(bundleID)': \(error.localizedDescription)")
        }
    }

    private static func handleSideloadIPA(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let rawPath = trimmedArg(args, "path")
        guard !rawPath.isEmpty else {
            return errorOutcome("Missing required parameter 'path'.")
        }

        let resolvedURL: URL
        switch resolveAllowedLocalIPAPath(rawPath) {
        case .success(let url):
            resolvedURL = url
        case .failure(let message):
            return errorOutcome(message)
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir), !isDir.boolValue else {
            return errorOutcome("IPA file does not exist at '\(rawPath)'.")
        }

        do {
            let record = try await LCSelfSignerManager.shared.sideloadIPA(from: resolvedURL) { frac, msg in
                if let progressHandler {
                    Task { @MainActor in
                        progressHandler("Sideload (\(Int(frac * 100))%)", msg)
                    }
                }
            }
            return jsonOutcome([
                "ok": true,
                "app": serializeSideloadedApp(record)
            ])
        } catch {
            return errorOutcome("Failed to sideload IPA: \(error.localizedDescription)")
        }
    }

    private static func handleMountDDI() async -> LCAgentToolExecutionOutcome {
        do {
            let message = try await LCSelfSignerManager.shared.mountDDI()
            let status = await MainActor.run { LCSelfSignerManager.shared.deviceToolsStatus }
            return jsonOutcome([
                "ok": true,
                "message": scrub(message),
                "device_tools": serializeDeviceToolsStatus(status)
            ])
        } catch {
            return errorOutcome("Failed to mount Developer Disk Image: \(error.localizedDescription)")
        }
    }

    private static func handleSetLocation(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let savedLocationQuery = trimmedArg(args, "saved_location")
        let presetQuery = trimmedArg(args, "preset")
        let lookupQuery = savedLocationQuery.isEmpty ? presetQuery : savedLocationQuery
        let latitude: Double
        let longitude: Double
        var label: String? = trimmedArg(args, "label").isEmpty ? nil : trimmedArg(args, "label")

        if !lookupQuery.isEmpty {
            let savedLocations = await MainActor.run { LCLocationStore.shared.savedLocations }
            let matched = savedLocations.first {
                $0.id.uuidString.caseInsensitiveCompare(lookupQuery) == .orderedSame
            } ?? savedLocations.first {
                $0.name.caseInsensitiveCompare(lookupQuery) == .orderedSame
            } ?? savedLocations.first {
                $0.name.localizedCaseInsensitiveContains(lookupQuery)
            }

            guard let saved = matched else {
                if savedLocations.isEmpty {
                    return errorOutcome("No saved locations are stored yet for '\(lookupQuery)'. Provide numeric 'latitude' and 'longitude'.")
                }
                let available = savedLocations.prefix(10).map(\.name).joined(separator: ", ")
                return errorOutcome("Unknown saved location '\(lookupQuery)'. Saved locations: \(available). Or provide numeric 'latitude' and 'longitude'.")
            }
            latitude = saved.latitude
            longitude = saved.longitude
            if label == nil {
                label = saved.name
            }
        } else {
            guard let lat = numberArg(args, "latitude"), let lon = numberArg(args, "longitude") else {
                return errorOutcome("Provide numeric 'latitude' and 'longitude', or a saved location name/ID via 'saved_location'.")
            }
            latitude = lat
            longitude = lon
        }

        do {
            try await LCSelfSignerManager.shared.setSimulatedLocation(
                latitude: latitude,
                longitude: longitude,
                label: label
            )
            let status = await MainActor.run { LCSelfSignerManager.shared.deviceToolsStatus }
            return jsonOutcome([
                "ok": true,
                "device_tools": serializeDeviceToolsStatus(status)
            ])
        } catch {
            return errorOutcome("Failed to set simulated location: \(error.localizedDescription)")
        }
    }

    private static func handleClearLocation() async -> LCAgentToolExecutionOutcome {
        do {
            try await LCSelfSignerManager.shared.clearSimulatedLocation()
            let status = await MainActor.run { LCSelfSignerManager.shared.deviceToolsStatus }
            return jsonOutcome([
                "ok": true,
                "device_tools": serializeDeviceToolsStatus(status)
            ])
        } catch {
            return errorOutcome("Failed to clear simulated location: \(error.localizedDescription)")
        }
    }

    private static func handleUninstallSideloaded(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("Destructive action 'uninstall_sideloaded' requires confirm=true.")
        }
        let bundleID = trimmedArg(args, "bundle_id")
        guard !bundleID.isEmpty else {
            return errorOutcome("Missing required parameter 'bundle_id'.")
        }

        do {
            try await LCSelfSignerManager.shared.uninstallSideloadedApp(bundleID: bundleID)
            return LCAgentToolExecutionOutcome(content: scrub("Uninstalled sideloaded app '\(bundleID)'."))
        } catch {
            return errorOutcome("Failed to uninstall '\(bundleID)': \(error.localizedDescription)")
        }
    }

    // MARK: - Serialization Helpers

    private static func serializePairingStatus(_ status: LCPairingStatus) -> [String: Any] {
        [
            "is_paired": status.isPaired,
            "record_kind": status.recordKind.rawValue,
            "device_udid": status.deviceUDID ?? "",
            "device_name": status.deviceName ?? "",
            "device_model": status.deviceModel ?? "",
            "last_verified_at": status.lastVerifiedAt.map(formatISO8601) ?? "",
            "cached_rppairing_port": status.cachedRPPairingPort.map(Int.init) ?? 0,
            "loopback_active": status.loopbackActive,
            "loopback_backend": status.loopbackBackend.rawValue,
            "wireguard_port_occupied_by_other_app": status.wireGuardPortOccupiedByOtherApp,
            "is_on_wifi": status.isOnWiFi,
            "is_cellular_only": status.isCellularOnly,
            "developer_mode_enabled": status.developerModeEnabled.map { $0 as Any } ?? NSNull()
        ]
    }

    private static func serializeSideloadedApp(_ app: LCSideloadedAppRecord) -> [String: Any] {
        [
            "display_name": app.displayName,
            "original_bundle_id": app.originalBundleID,
            "signed_bundle_id": app.signedBundleID,
            "version": app.version,
            "account_id": app.accountID,
            "team_id": app.teamID,
            "certificate_serial": app.certificateSerial,
            "profile_uuid": app.profileUUID ?? "",
            "extension_count": app.extensions.count,
            "is_self_livecontainer": app.isSelfLiveContainer,
            "installed_at": formatISO8601(app.installedAt),
            "last_refreshed_at": formatISO8601(app.lastRefreshedAt),
            "expiration_date": formatISO8601(app.expirationDate),
            "days_remaining": app.daysRemaining,
            "is_expiring_soon": app.isExpiringSoon,
            "is_expired": app.isExpired,
            "has_cached_ipa": app.cachedIPAFileName != nil
        ]
    }

    private static func serializeRefreshSummary(_ summary: LCRefreshSummary) -> [String: Any] {
        let scrubbedFailures = summary.failedItems.mapValues { scrub($0) }
        return [
            "ok": summary.failedItems.isEmpty,
            "refreshed_bundle_ids": summary.refreshedBundleIDs,
            "profile_only_count": summary.profileOnlyCount,
            "full_resign_count": summary.fullResignCount,
            "failed_items": scrubbedFailures,
            "duration_seconds": (summary.durationSeconds * 100).rounded() / 100,
            "synced_jitless_cert": summary.syncedJITLessCert
        ]
    }

    private static func serializeDeviceToolsStatus(_ status: LCDeviceToolsStatus) -> [String: Any] {
        [
            "ddi_mounted": status.ddiMounted,
            "ddi_version": status.ddiVersion ?? "",
            "ddi_cached_locally": status.ddiCachedLocally,
            "is_simulating_location": status.isSimulatingLocation,
            "simulated_latitude": status.simulatedLatitude.map { $0 as Any } ?? NSNull(),
            "simulated_longitude": status.simulatedLongitude.map { $0 as Any } ?? NSNull(),
            "simulated_label": status.simulatedLabel ?? ""
        ]
    }

    // MARK: - Sandbox Path Validation

    private enum LocalPathResult {
        case success(URL)
        case failure(String)
    }

    private static func resolveAllowedLocalIPAPath(_ rawPath: String) -> LocalPathResult {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\\"), !trimmed.contains("\0") else {
            return .failure("Invalid IPA path '\(rawPath)'.")
        }

        let allowedRoots: [(prefix: String, url: URL)] = [
            ("documents/", LCPath.docPath),
            ("studioprojects/", LCPath.studioProjectsPath),
            ("appgroup/", LCPath.lcGroupDocPath),
            ("tmp/", FileManager.default.temporaryDirectory)
        ]

        if trimmed.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL
            for (_, root) in allowedRoots {
                let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
                let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
                if candidate.path.hasPrefix(rootPrefix) {
                    return .success(candidate)
                }
            }
            return .failure("Blocked out-of-sandbox path '\(rawPath)'. Allowed roots: Documents/, StudioProjects/, AppGroup/, and tmp/.")
        }

        let parts = trimmed.split(separator: "/")
        if parts.contains("..") {
            return .failure("Path traversal ('..') is not allowed.")
        }

        let lowered = trimmed.lowercased()
        for (prefix, root) in allowedRoots {
            if lowered.hasPrefix(prefix) {
                let remainder = String(trimmed.dropFirst(prefix.count))
                let candidate = root.appendingPathComponent(remainder).resolvingSymlinksInPath().standardizedFileURL
                let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
                let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
                guard candidate.path.hasPrefix(rootPrefix) else {
                    return .failure("Blocked path escaping root '\(prefix)'.")
                }
                return .success(candidate)
            }
        }

        for (_, root) in allowedRoots {
            let candidate = root.appendingPathComponent(trimmed).resolvingSymlinksInPath().standardizedFileURL
            let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
            let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
            if candidate.path.hasPrefix(rootPrefix), FileManager.default.fileExists(atPath: candidate.path) {
                return .success(candidate)
            }
        }

        return .failure("Could not find IPA at '\(rawPath)' under Documents/, StudioProjects/, AppGroup/, or tmp/.")
    }

    // MARK: - JSON & Argument Helpers

    private static func trimmedArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func numberArg(_ args: [String: LCJSONValue], _ key: String) -> Double? {
        guard let value = args[key] else { return nil }
        if let n = value.doubleValue {
            return n
        }
        if let s = value.stringValue {
            return Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private static func scrub(_ text: String) -> String {
        LCAgentKeychain.scrubSecrets(from: LCSelfSignerKeychain.scrubSensitiveTokens(text))
    }

    private static func jsonOutcome(_ object: [String: Any]) -> LCAgentToolExecutionOutcome {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return errorOutcome("Failed to serialize SelfSigner tool response.")
        }
        return LCAgentToolExecutionOutcome(content: scrub(text))
    }

    private static func errorOutcome(_ message: String) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(content: scrub(message), isError: true)
    }

    private static func schema(
        properties: [String: LCJSONValue],
        required: [String]
    ) -> [String: LCJSONValue] {
        var dict: [String: LCJSONValue] = [
            "type": .string("object"),
            "properties": .object(properties)
        ]
        if !required.isEmpty {
            dict["required"] = .array(required.map { .string($0) })
        }
        return dict
    }

    private static func prop(_ type: String, _ description: String) -> LCJSONValue {
        .object([
            "type": .string(type),
            "description": .string(description)
        ])
    }

    private static func enumProp(_ values: [String], _ description: String) -> LCJSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(values.map { .string($0) }),
            "description": .string(description)
        ])
    }
}
