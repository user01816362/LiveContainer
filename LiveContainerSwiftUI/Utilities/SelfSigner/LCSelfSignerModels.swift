//
//  LCSelfSignerModels.swift
//  LiveContainerSwiftUI
//

import Foundation

// MARK: - Anisette Configuration

enum LCAnisetteStrategy: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Mac/Windows Remote Anisette v3 pool first (0 MB Unicorn RAM, ~150 ms, passes Apple's -80046 check),
    /// with automatic fallback to On-Device Anisette (ODA) when all remote servers fail.
    case smartHybrid = "smart_hybrid"
    /// Remote Anisette v3 servers only (never initializes Unicorn emulator).
    case remoteOnly = "remote_only"
    /// On-Device Anisette (local libraries + TCI) first, with remote fallback.
    case odaFirst = "oda_first"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .smartHybrid: "Smart Hybrid (Recommended)"
        case .remoteOnly: "Remote Anisette v3 Only"
        case .odaFirst: "On-Device Anisette First"
        }
    }

    var summary: String {
        switch self {
        case .smartHybrid: "Fast remote Mac/Windows Anisette v3 (0 MB RAM) with automatic On-Device Anisette fallback."
        case .remoteOnly: "Uses remote Anisette v3 servers only without loading the on-device emulator."
        case .odaFirst: "Generates Anisette headers locally on-device first, falling back to remote servers if rejected."
        }
    }
}

enum LCADIServerFamily: String, Codable, Sendable {
    case mac = "mac"
    /// The newer macOS ADI library, whose identities do not interchange with `.mac`.
    case newerMac = "newerMac"
    case windows = "windows"
    case custom = "custom"
    case oda = "oda"
}

struct LCAnisetteServerConfig: Codable, Identifiable, Hashable, Sendable {
    var id: String { url }
    var name: String
    var url: String
    var family: LCADIServerFamily
    var isEnabled: Bool = true
}

enum LCAnisetteDefaults {
    /// Apple GSA requires `<Mac OS X;26.6;...>` rather than `<macOS;26.6;...>` to avoid HTTP 503.
    static let clientInfo = "<MacBookPro18,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    static let userAgent = "AuthKit/1 (Macintosh; OS X 26.6) (com.apple.akd/1.0)"
    /// Alternative identity for accounts that refuse the default sign-in.
    static let xcodeClientInfo = "<MacBookPro17,1> <Mac OS X;27.2.1;26B131> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    static let xcodeUserAgent = "akd/1.0 CFNetwork/3896.200.61 Darwin/27.2.0"
    static let windowsClientInfo = "<PC> <Windows;6.2(0,0);9200> <com.apple.AuthKit/1 (com.apple.iTunes/12.12.4.1)>"
    static let akdUserAgent = "akd/1.0 CFNetwork/808.1.4"
    static let defaultODASourceURL = URL(string: "https://servers.sidestore.io/servers.json")!
    static let fallbackODASourceURL = URL(string: "https://zzz.haus/oda.json")!

    /// Servers are ordered by reliability. Dead/unreachable endpoints stay listed
    /// but disabled so a user's saved selection never silently pins a dead host.
    /// All enabled servers run Apple's macOS ADI library, so identities must be
    /// keyed per host and provisioned with `clientInfo`/`userAgent` above
    /// (`Mac OS X;26.6`, which Apple accepts; `<macOS;` triggers HTTP 503 and
    /// older Mac OS X versions trigger -22410/-23782).
    static let defaultServers: [LCAnisetteServerConfig] = [
        LCAnisetteServerConfig(name: "Mac Anisette 1", url: "https://ani.iloader.app", family: .mac),
        LCAnisetteServerConfig(name: "Mac Anisette 2", url: "https://new.ani.sidestore.io", family: .mac),
        LCAnisetteServerConfig(name: "Mac Anisette 3", url: "https://mac-ani.jkcoxson.com", family: .newerMac),
        LCAnisetteServerConfig(name: "Mac Anisette 4", url: "https://ani.jkcoxson.com", family: .newerMac),
        LCAnisetteServerConfig(name: "Mac Anisette 5", url: "https://ani3.stikstore.app", family: .mac),
        LCAnisetteServerConfig(name: "Mac Anisette 6", url: "https://ani2.stikstore.app", family: .mac),
        LCAnisetteServerConfig(name: "Mac Anisette Pool (offline)", url: "https://anisette.lillq.me", family: .mac, isEnabled: false),
        LCAnisetteServerConfig(name: "Mac Anisette 6 (offline)", url: "https://ani2.iloader.app", family: .mac, isEnabled: false),
        LCAnisetteServerConfig(name: "Windows Anisette (offline)", url: "https://win.ani.sidestore.io", family: .windows, isEnabled: false)
    ]
}

// MARK: - Accounts & Teams

enum LCTeamKind: String, Codable, Sendable {
    case free
    case individual
    case organization
    case unknown

    var isPaid: Bool {
        self == .individual || self == .organization
    }

    var displayName: String {
        switch self {
        case .free: "Free Personal Team (7 days)"
        case .individual: "Paid Individual (1 year)"
        case .organization: "Paid Organization (1 year)"
        case .unknown: "Developer Team"
        }
    }
}

struct LCSignerTeamRecord: Codable, Identifiable, Hashable, Sendable {
    var id: String { teamID }
    var teamID: String
    var name: String
    var kind: LCTeamKind
}

struct LCSignerAccountRecord: Codable, Identifiable, Hashable, Sendable {
    var id: String // Normalized lowercased Apple ID or DSID-backed stable ID
    var appleID: String
    var displayName: String
    var dsid: String
    var teams: [LCSignerTeamRecord]
    var selectedTeamID: String
    var activeCertificateSerial: String?
    var activeCertificateName: String?
    var activeCertificateExpiry: Date?
    var lastSignedInAt: Date
    var lastRefreshedAt: Date?

    var selectedTeam: LCSignerTeamRecord? {
        teams.first(where: { $0.teamID == selectedTeamID }) ?? teams.first
    }

    var isPaidTeam: Bool {
        selectedTeam?.kind.isPaid ?? false
    }
}

// MARK: - Certificates & App IDs

struct LCSignerCertificateRecord: Codable, Identifiable, Hashable, Sendable {
    var id: String { serialNumber }
    var serialNumber: String
    var certificateID: String?
    var name: String
    var machineName: String
    var teamID: String
    var expirationDate: Date?
    var isLocalKeyAvailable: Bool
    var isXcodeManaged: Bool
}

struct LCSignerAppIDRecord: Codable, Identifiable, Hashable, Sendable {
    var id: String { appIDIdentifier }
    var appIDIdentifier: String
    var name: String
    var bundleIdentifier: String
    var expirationDate: Date?
    var isWildcard: Bool { bundleIdentifier.contains("*") }
}

// MARK: - Sideloaded Apps & Extension Mapping

struct LCSignedExtensionRecord: Codable, Identifiable, Hashable, Sendable {
    var id: String { signedBundleID }
    var relativePath: String // e.g. "PlugIns/LiveProcess.appex" or "Extensions/Foo.appex"
    var originalBundleID: String
    var signedBundleID: String
    var profileUUID: String?
}

struct LCSideloadedAppRecord: Codable, Identifiable, Hashable, Sendable {
    var id: String { signedBundleID }
    var displayName: String
    var originalBundleID: String
    var signedBundleID: String
    var version: String
    var accountID: String
    var teamID: String
    var certificateSerial: String
    var profileUUID: String?
    var extensions: [LCSignedExtensionRecord]
    var isSelfLiveContainer: Bool
    var installedAt: Date
    var lastRefreshedAt: Date
    var expirationDate: Date
    var cachedIPAFileName: String?

    var timeRemaining: TimeInterval {
        expirationDate.timeIntervalSinceNow
    }

    var daysRemaining: Int {
        max(0, Int(ceil(timeRemaining / 86_400)))
    }

    var isExpiringSoon: Bool {
        timeRemaining <= 48 * 3600
    }

    var isExpired: Bool {
        timeRemaining <= 0
    }
}

// MARK: - Pairing, Loopback & Device Tools

enum LCPairingRecordKind: String, Codable, Sendable {
    case none
    case rpPairing = "rppairing"
    case lockdown = "lockdown"
    case both = "both"
}

enum LCLoopbackBackend: String, Codable, Sendable {
    case none
    case wireGuardReflector = "wireguard"
    case localDevVPN = "localdevvpn"
    /// A tunnel interface owns the default route, so it is a full-tunnel proxy
    /// (Clash, Surge, Stash, Loon, Karing and similar), not a pairing tunnel.
    case fullTunnelProxy = "fulltunnelproxy"
}

struct LCPairingStatus: Equatable, Sendable {
    var recordKind: LCPairingRecordKind = .none
    var deviceUDID: String?
    var deviceName: String?
    var deviceModel: String?
    var lastVerifiedAt: Date?
    var cachedRPPairingPort: UInt16?
    var loopbackActive: Bool = false
    var loopbackBackend: LCLoopbackBackend = .none
    var wireGuardPortOccupiedByOtherApp: Bool = false
    var isOnWiFi: Bool = false
    var isCellularOnly: Bool = false
    var developerModeEnabled: Bool? = nil

    var isPaired: Bool {
        recordKind != .none
    }
}

enum LCSelfSignerHealth: String, Sendable {
    case ready          // Account + cert + pairing healthy and >48h left
    case attention      // Expiring <=48h or pairing/loopback needs attention
    case expiredOrError // Expired app, missing cert, or auth error
    case unconfigured   // No account signed in yet
}

struct LCDeviceToolsStatus: Equatable, Sendable {
    var ddiMounted: Bool = false
    var ddiVersion: String?
    var ddiCachedLocally: Bool = false
    var isSimulatingLocation: Bool = false
    var simulatedLatitude: Double?
    var simulatedLongitude: Double?
    var simulatedLabel: String?
}

// MARK: - Settings Configuration

struct LCSelfSignerSettings: Codable, Equatable, Sendable {
    var autoSyncJITLessCertificate: Bool = true
    var autoRefreshRemindersEnabled: Bool = true
    var reminderLeadHours: Int = 36
    /// Apple rejects Android-ADI On-Device Anisette (-80046 / -45063) for Apple
    /// Account sign-in since 2026-10-21, so remote macOS-ADI v3 is the default.
    var anisetteStrategy: LCAnisetteStrategy = .remoteOnly
    var customAnisetteURL: String = ""
    /// nil = Auto (try the pool in order); otherwise only the selected server is used.
    var preferredAnisetteServerURL: String? = nil
    var preferProfileOnlyRefresh: Bool = true
    var reuseMainAppIDWhenPossible: Bool = false
    var stripWatchAppsOnSign: Bool = true
    var lastWorkingAnisetteURL: String?
    /// Off unless switched on. Presents the Xcode developer-service identity.
    var presentAsXcodeIdentity: Bool = false
}

// MARK: - Persistent Store Snapshot (Non-Sensitive Metadata Only)

struct LCSelfSignerStoreSnapshot: Codable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = currentSchemaVersion
    var accounts: [LCSignerAccountRecord] = []
    var activeAccountID: String?
    var sideloadedApps: [LCSideloadedAppRecord] = []
    var settings: LCSelfSignerSettings = LCSelfSignerSettings()
    var cachedDeviceUDID: String?
    var cachedDeviceName: String?
    var cachedDeviceModel: String?
    var cachedRPPairingPort: UInt16?
    var lastPairingVerifiedAt: Date?
}

// MARK: - Two-Factor Interactive Prompt

struct LCTwoFactorPhoneOption: Identifiable, Hashable, Sendable {
    let id: String
    let number: String
}

enum LCTwoFactorPromptKind: Equatable, Sendable {
    case chooseMethod(phones: [LCTwoFactorPhoneOption])
    case trustedDeviceCode(errorMessage: String?, phones: [LCTwoFactorPhoneOption] = [])
    case smsCode(phones: [LCTwoFactorPhoneOption], activePhoneID: String, errorMessage: String?)
    case voiceCode(phones: [LCTwoFactorPhoneOption], activePhoneID: String, errorMessage: String?)
}

enum LCTwoFactorUserReply: Sendable {
    case code(String)
    case useTrustedDevice
    case useSMS(phoneID: String)
    case useVoice(phoneID: String)
    case cancel
}

// MARK: - Refresh Result & Errors

struct LCRefreshSummary: Codable, Sendable {
    var refreshedBundleIDs: [String]
    var profileOnlyCount: Int
    var fullResignCount: Int
    var failedItems: [String: String]
    var durationSeconds: Double
    var syncedJITLessCert: Bool

    var formattedDuration: String {
        String(format: "%.1fs", max(0.1, durationSeconds))
    }

    var methodDescription: String {
        if profileOnlyCount > 0 && fullResignCount == 0 {
            return "Fast profile refresh"
        }
        if fullResignCount > 0 && profileOnlyCount == 0 {
            return "Full re-sign"
        }
        if profileOnlyCount > 0 && fullResignCount > 0 {
            return "Fast & full refresh"
        }
        return "Signed"
    }
}

enum LCSelfSignerError: LocalizedError, Sendable {
    case notSignedIn
    case accountNotFound(String)
    case missingTeam
    case missingCertificate
    case missingPairingFile
    case loopbackUnavailable(String)
    case wireGuardPortInUse
    case cellularOnlyNeedsWiFi
    case pairingFailed(String)
    case tunnelFailed(String)
    case anisetteFailed(String)
    case authenticationCancelled
    case authenticationFailed(String)
    case sessionExpired(appleID: String)
    case portalError(String)
    case signingFailed(String)
    case installationFailed(String)
    case ddiFailed(String)
    case locationFailed(String)
    case invalidIPA(String)
    case securityPolicyBlocked(String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "No Apple Account is signed in. Open the Account Hub to sign in first."
        case .accountNotFound(let id):
            return "Account '\(id)' was not found."
        case .missingTeam:
            return "No Apple Developer team is available for this account."
        case .missingCertificate:
            return "No local signing certificate is available. Sign in or regenerate your certificate in Account Hub."
        case .missingPairingFile:
            return "No pairing record found. Pair this device on iOS 27+ or import an .rppairing file first."
        case .loopbackUnavailable(let detail):
            return "Local loopback is not answering. Turn on Loopback in WireGuard (or connect a /32 pairing tunnel such as LocalDevVPN) on Wi-Fi, then retry. If a full-tunnel proxy is connected, exclude 10.7.0.0/24 from it. (\(detail))"
        case .wireGuardPortInUse:
            return "UDP port 127.0.0.1:51820 is already held by another app. Swipe away that app and retry."
        case .cellularOnlyNeedsWiFi:
            return "On cellular data without Wi-Fi, iOS blocks local pairing tunnels over WireGuard. Connect to Wi-Fi and try again."
        case .pairingFailed(let msg):
            return "Device pairing failed: \(msg)"
        case .tunnelFailed(let msg):
            return "Device tunnel error: \(msg)"
        case .anisetteFailed(let msg):
            return "Anisette error: \(msg)"
        case .authenticationCancelled:
            return "Sign-in was cancelled."
        case .authenticationFailed(let msg):
            return "Apple Account authentication failed: \(msg)"
        case .sessionExpired(let appleID):
            return "Apple session for \(appleID) expired. Please sign in again to continue."
        case .portalError(let msg):
            return "Apple Developer Portal error: \(msg)"
        case .signingFailed(let msg):
            return "App signing failed: \(msg)"
        case .installationFailed(let msg):
            return "Device installation failed: \(msg)"
        case .ddiFailed(let msg):
            return "Developer Disk Image error: \(msg)"
        case .locationFailed(let msg):
            return "Location Simulation error: \(msg)"
        case .invalidIPA(let msg):
            return "Invalid IPA or app bundle: \(msg)"
        case .securityPolicyBlocked(let msg):
            return msg
        }
    }
}
