//
//  LCMachOSecurityTriage.swift
//  LiveContainerSwiftUI
//
//  Read-only static security-posture, Mach-O hardening, Info.plist/entitlements,
//  weak-crypto/telemetry import, per-section Shannon entropy, and framework-stack
//  auditor for iOS app bundles and standalone Mach-O binaries.
//

import Foundation
import MachO

enum LCSecurityTriageSeverity: String, Codable, Hashable, Sendable {
    case critical = "Critical", high = "High", medium = "Medium", low = "Low", info = "Info"
}

struct LCSecurityTriageFinding: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let category: String
    let severity: LCSecurityTriageSeverity
    let title: String
    let detail: String
}

struct LCSectionEntropyEntry: Identifiable, Hashable, Codable, Sendable {
    var id: String { "\(segmentName),\(sectionName)" }
    let segmentName: String
    let sectionName: String
    let sizeBytes: UInt64
    let entropyBitsPerByte: Double
    let isHighEntropy: Bool
}

struct LCMachOSecurityTriageReport: Sendable {
    let targetName: String
    let targetPath: String
    let bundleURL: URL?
    let architecture: String
    let uuid: String?
    let isEncrypted: Bool
    let cryptID: UInt32
    let hasSCInfoOrReceipt: Bool
    let isPIE: Bool
    let usesARC: Bool
    let hasStackCanary: Bool
    let isRestricted: Bool
    let allowsStackExecution: Bool
    let usesPAC: Bool
    let codeSignSummary: String
    let signerCertificates: [LCMachOCMSSignerCert]
    let slotChecks: [LCMachOCodeDirectorySlotCheck]
    let frameworkStack: [LCResourceInspectionReport]
    let weakCryptoAPIs: [String]
    let telemetryFrameworks: [String]
    let sectionEntropies: [LCSectionEntropyEntry]
    let findings: [LCSecurityTriageFinding]

    func renderMarkdownReport() -> String {
        var lines: [String] = [
            "# Security Triage Report — \(targetName)", "",
            "## Binary Posture",
            "- **Architecture**: `\(architecture)`\(usesPAC ? " (PAC / Pointer Auth)" : "")",
            "- **UUID**: `\(uuid ?? "none")`",
            "- **Encryption**: \(isEncrypted ? "FairPlay Encrypted (cryptid = \(cryptID))" : "Decrypted (cryptid = 0)")",
            "- **SC_Info / App Receipt**: \(hasSCInfoOrReceipt ? "Present" : "Absent")",
            "- **Hardening**: PIE=\(isPIE ? "yes" : "NO"), ARC=\(usesARC ? "yes" : "no"), StackCanary=\(hasStackCanary ? "yes" : "no"), __RESTRICT=\(isRestricted ? "yes" : "no"), StackExec=\(allowsStackExecution ? "YES (RISK)" : "no")",
            "- **Code Signature**: \(codeSignSummary)"
        ]
        if !signerCertificates.isEmpty {
            lines.append("\n## CMS Signer Certificates (\(signerCertificates.count))")
            for c in signerCertificates {
                let org = c.organization.map { " | Org: \($0)" } ?? ""
                let ou = c.organizationalUnit.map { " | OU/Team: \($0)" } ?? ""
                let valid = (c.notBefore != nil || c.notAfter != nil) ? " | Valid: \(c.notBefore ?? "?") -> \(c.notAfter ?? "?")" : ""
                lines.append("- **\(c.commonName)**\(org)\(ou)\(valid) | SHA256: `\(c.sha256Fingerprint.prefix(16))…`")
            }
        }
        if !slotChecks.isEmpty {
            lines.append("\n## CodeDirectory Special-Slot Integrity")
            for s in slotChecks {
                lines.append("- **\(s.slotName)**: `\(s.status.uppercased())` (expected `\(s.expectedHashPrefix)…`, actual `\(s.actualHashPrefix ?? "n/a")`)")
            }
        }
        if !frameworkStack.isEmpty {
            lines.append("\n## Detected Runtime / Framework Stack")
            for fw in frameworkStack { lines.append("- **\(fw.format)**: \(fw.summary)") }
        }
        if !weakCryptoAPIs.isEmpty {
            lines.append("\n## Weak / Legacy Crypto Symbols (\(weakCryptoAPIs.count))")
            lines.append("- " + weakCryptoAPIs.map { "`\($0)`" }.joined(separator: ", "))
        }
        if !telemetryFrameworks.isEmpty {
            lines.append("\n## Telemetry / Analytics / Crash SDKs (\(telemetryFrameworks.count))")
            lines.append("- " + telemetryFrameworks.joined(separator: ", "))
        }
        if !sectionEntropies.isEmpty {
            let highCount = sectionEntropies.filter(\.isHighEntropy).count
            lines.append("\n## Section Shannon Entropy (High-Entropy > 7.2 bits/byte: \(highCount))")
            lines.append("| Segment | Section | Size | Entropy (bits/B) | Flag |")
            lines.append("| --- | --- | ---: | ---: | --- |")
            for s in sectionEntropies.prefix(24) {
                let sz = ByteCountFormatter.string(fromByteCount: Int64(min(s.sizeBytes, UInt64(Int64.max))), countStyle: .file)
                lines.append(String(format: "| `%@` | `%@` | %@ | %.3f | %@ |", s.segmentName, s.sectionName, sz, s.entropyBitsPerByte, s.isHighEntropy ? "HIGH ENTROPY" : "ok"))
            }
        }
        if !findings.isEmpty {
            lines.append("\n## Findings (\(findings.count))")
            for f in findings { lines.append("- **[\(f.severity.rawValue)][\(f.category)] \(f.title)**: \(f.detail)") }
        }
        return lines.joined(separator: "\n")
    }
}

/// Read-only static security-posture & compatibility auditor.
enum LCMachOSecurityTriage {
    private static let highEntropyThreshold: Double = 7.2
    private static let maxEntropyBytesPerSection: UInt64 = 2 * 1024 * 1024
    private static let entropyChunkSize = 256 * 1024

    private static let weakCryptoCandidates: [(symbol: String, label: String)] = [
        ("_CC_MD2", "CC_MD2"), ("_CC_MD4", "CC_MD4"), ("_CC_MD5", "CC_MD5"), ("_CC_MD5_Init", "CC_MD5_Init"),
        ("_CC_SHA1", "CC_SHA1"), ("_CC_SHA1_Init", "CC_SHA1_Init"), ("_EVP_md5", "EVP_md5"),
        ("_EVP_sha1", "EVP_sha1"), ("_EVP_des_ecb", "EVP_des_ecb"), ("_EVP_rc4", "EVP_rc4"),
        ("_DES_ecb_encrypt", "DES_ecb_encrypt"), ("_RC4", "RC4"),
        ("kCCAlgorithmDES", "kCCAlgorithmDES"), ("kCCAlgorithmRC4", "kCCAlgorithmRC4"), ("kCCAlgorithmRC2", "kCCAlgorithmRC2")
    ]

    private static let telemetryPatterns: [(needle: String, label: String)] = [
        ("firebaseanalytics", "Firebase Analytics"), ("firebasecrashlytics", "Firebase Crashlytics"),
        ("crashlytics", "Crashlytics"), ("googleappmeasurement", "Google App Measurement"),
        ("appsflyer", "AppsFlyer"), ("adjust", "Adjust"), ("amplitude", "Amplitude"),
        ("mixpanel", "Mixpanel"), ("segment", "Segment"), ("sentry", "Sentry"),
        ("bugsnag", "Bugsnag"), ("datadog", "Datadog"), ("onesignal", "OneSignal"),
        ("braze", "Braze"), ("appcenter", "AppCenter"), ("flurry", "Flurry"),
        ("fbsdkcorekit", "Meta / Facebook SDK"), ("kochava", "Kochava"), ("branch", "Branch"),
        ("singular", "Singular"), ("clevertap", "CleverTap"), ("newrelic", "New Relic"), ("dynatrace", "Dynatrace")
    ]

    /// Performs a comprehensive read-only security triage on an `.app` bundle or Mach-O binary.
    static func audit(
        url: URL, sliceIndex: Int? = nil, rootURL: URL? = nil, needsSecurityScope: Bool = false
    ) throws -> LCMachOSecurityTriageReport {
        let scopeRoot = rootURL ?? url
        return try LCFileExplorerService.withSecurityScope(rootURL: scopeRoot, needsSecurityScope: needsSecurityScope) {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
                throw LCMachOInspectorError.notMachOFile
            }
            let bundleURL: URL?
            let binaryURL: URL
            if isDir.boolValue {
                bundleURL = url
                guard let resolved = LCBoundedFileReader.resolveMachOExecutableURL(for: url) else {
                    throw LCMachOInspectorError.notMachOFile
                }
                binaryURL = resolved
            } else {
                binaryURL = url
                let parent = url.deletingLastPathComponent()
                let ext = parent.pathExtension.lowercased()
                bundleURL = (ext == "app" || ext == "framework" || ext == "appex") ? parent : nil
            }

            let context = try LCMachOParser.parseSliceContext(
                at: binaryURL, sliceIndex: sliceIndex, bundleRootURL: bundleURL,
                rootURL: scopeRoot, needsSecurityScope: false
            )
            let overview = context.overview
            let header = overview.header
            let codeSign = overview.codeSign

            var findings: [LCSecurityTriageFinding] = []
            func add(_ id: String, _ cat: String, _ sev: LCSecurityTriageSeverity, _ title: String, _ detail: String) {
                findings.append(LCSecurityTriageFinding(id: id, category: cat, severity: sev, title: title, detail: detail))
            }

            let allowsStackExec = (header.flags & UInt32(MH_ALLOW_STACK_EXECUTION)) != 0
            let usesPAC = (header.architectureName == "arm64e")
            let hasSCInfoOrReceipt = detectFairPlayArtifacts(in: bundleURL)

            if header.isEncrypted {
                add("fairplay_encrypted", "Encryption", .high, "FairPlay Encrypted Binary (cryptid = \(header.cryptID))",
                    "Binary pages are encrypted on disk; static metadata/disassembly is restricted until decrypted.")
            }
            if !header.isPIE && header.fileType == UInt32(MH_EXECUTE) {
                add("no_pie", "Hardening", .high, "PIE (ASLR) Disabled", "Executable lacks MH_PIE flag.")
            }
            if allowsStackExec {
                add("stack_exec", "Hardening", .critical, "Executable Stack Allowed (MH_ALLOW_STACK_EXECUTION)",
                    "Binary marks stack pages executable, increasing memory-corruption exploitability.")
            }
            if !header.hasStackCanary {
                add("no_stack_canary", "Hardening", .low, "No Stack Canary Imports Detected",
                    "Neither ___stack_chk_fail nor ___stack_chk_guard was found in imports/strtab.")
            }
            if header.isRestricted {
                add("restricted_segment", "Hardening", .info, "__RESTRICT Segment Present",
                    "Binary includes __RESTRICT,__restrict to block DYLD_INSERT_LIBRARIES on stock iOS.")
            }

            let mismatches = codeSign.codeDirectorySlotChecks.filter { $0.status == "mismatch" }
            if !codeSign.isSigned {
                add("unsigned", "CodeSign", .medium, "Unsigned Binary", "No LC_CODE_SIGNATURE found.")
            } else if !mismatches.isEmpty {
                add("cd_slot_mismatch", "CodeSign", .high, "CodeDirectory Special-Slot Hash Mismatch",
                    "Modified or out-of-sync slots detected: \(mismatches.map(\.slotName).joined(separator: ", ")).")
            }

            auditEntitlements(codeSign.entitlementsSummary, into: &findings)
            if let bundleURL { auditInfoPlist(at: bundleURL.appendingPathComponent("Info.plist"), into: &findings) }

            let reader = try LCBoundedFileReader(url: binaryURL)
            let weakCrypto = scanWeakCryptoSymbols(context: context, reader: reader)
            if !weakCrypto.isEmpty {
                add("weak_crypto", "Crypto", .medium, "Legacy / Weak Crypto APIs Referenced (\(weakCrypto.count))",
                    "Found references to \(weakCrypto.joined(separator: ", ")). Verify these are not used for security-sensitive crypto.")
            }

            let telemetry = scanTelemetryFrameworks(dylibs: overview.dylibs, bundleURL: bundleURL)
            if !telemetry.isEmpty {
                add("telemetry_sdks", "Privacy", .info, "Telemetry / Analytics SDKs Linked (\(telemetry.count))", telemetry.joined(separator: ", "))
            }

            let entropies = computeSectionEntropies(context: context, reader: reader)
            let highEntropy = entropies.filter(\.isHighEntropy)
            if !highEntropy.isEmpty {
                let desc = highEntropy.prefix(6).map { String(format: "%@,%@ (%.2f b/B)", $0.segmentName, $0.sectionName, $0.entropyBitsPerByte) }.joined(separator: ", ")
                add("high_entropy_sections", "Packing/Obfuscation", .medium, "\(highEntropy.count) High-Entropy Section(s) (> 7.2 bits/byte)",
                    "Possible packed, compressed, encrypted, or obfuscated payload: \(desc).")
            }

            let frameworkStack = bundleURL.map { LCCrossPlatformInspectors.inspectBundleFrameworks(at: $0) } ?? []
            let csSummary: String = {
                if !codeSign.isSigned { return "Unsigned" }
                if codeSign.isAdHoc { return "Ad-Hoc (ID: \(codeSign.identifier ?? "none"))" }
                let team = codeSign.teamIdentifier.map { ", Team: \($0)" } ?? ""
                let certs = codeSign.cmsSignerCertificates.isEmpty ? "" : ", \(codeSign.cmsSignerCertificates.count) CMS cert(s)"
                return "Signed (ID: \(codeSign.identifier ?? "none")\(team)\(certs))"
            }()

            return LCMachOSecurityTriageReport(
                targetName: bundleURL?.lastPathComponent ?? binaryURL.lastPathComponent,
                targetPath: url.path, bundleURL: bundleURL, architecture: header.architectureName, uuid: header.uuid,
                isEncrypted: header.isEncrypted, cryptID: header.cryptID, hasSCInfoOrReceipt: hasSCInfoOrReceipt,
                isPIE: header.isPIE, usesARC: header.usesARC, hasStackCanary: header.hasStackCanary,
                isRestricted: header.isRestricted, allowsStackExecution: allowsStackExec, usesPAC: usesPAC,
                codeSignSummary: csSummary, signerCertificates: codeSign.cmsSignerCertificates,
                slotChecks: codeSign.codeDirectorySlotChecks, frameworkStack: frameworkStack,
                weakCryptoAPIs: weakCrypto, telemetryFrameworks: telemetry,
                sectionEntropies: entropies, findings: findings
            )
        }
    }

    // MARK: - Sub-Audits

    private static func detectFairPlayArtifacts(in bundleURL: URL?) -> Bool {
        guard let bundleURL else { return false }
        let fm = FileManager.default
        return ["SC_Info", "_MASReceipt/receipt", "StoreKit/receipt"]
            .contains { fm.fileExists(atPath: bundleURL.appendingPathComponent($0).path) }
    }

    private static func auditEntitlements(_ entries: [(key: String, value: String)], into findings: inout [LCSecurityTriageFinding]) {
        for (key, value) in entries {
            let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if key == "get-task-allow" && (lower == "true" || lower == "1") {
                findings.append(LCSecurityTriageFinding(id: "ent_get_task_allow", category: "Entitlements", severity: .high,
                    title: "Debuggable Entitlement (get-task-allow = true)", detail: "Allows debugger attachment and dynamic process inspection."))
            } else if key == "com.apple.developer.associated-domains" && !value.isEmpty {
                findings.append(LCSecurityTriageFinding(id: "ent_associated_domains", category: "Entitlements", severity: .info,
                    title: "Associated Domains / Universal Links", detail: value))
            } else if key == "keychain-access-groups" && !value.isEmpty {
                findings.append(LCSecurityTriageFinding(id: "ent_keychain_groups", category: "Entitlements", severity: .info,
                    title: "Keychain Access Groups", detail: value))
            } else if key == "task_for_pid-allow" || key == "platform-application" || key.hasPrefix("com.apple.private.") {
                findings.append(LCSecurityTriageFinding(id: "ent_private_\(key)", category: "Entitlements", severity: .medium,
                    title: "Privileged / Private Entitlement: \(key)", detail: "\(key) = \(value)"))
            }
        }
    }

    private static func auditInfoPlist(at plistURL: URL, into findings: inout [LCSecurityTriageFinding]) {
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return }

        if let ats = plist["NSAppTransportSecurity"] as? [String: Any] {
            if (ats["NSAllowsArbitraryLoads"] as? Bool) == true {
                findings.append(LCSecurityTriageFinding(id: "ats_arbitrary_loads", category: "ATS", severity: .high,
                    title: "NSAllowsArbitraryLoads Enabled", detail: "App disables ATS globally, permitting cleartext HTTP to any host."))
            }
            if (ats["NSAllowsArbitraryLoadsInWebContent"] as? Bool) == true {
                findings.append(LCSecurityTriageFinding(id: "ats_web_content", category: "ATS", severity: .medium,
                    title: "NSAllowsArbitraryLoadsInWebContent Enabled", detail: "WebViews are permitted to load insecure cleartext HTTP content."))
            }
            if let domains = ats["NSExceptionDomains"] as? [String: Any] {
                let insecure = domains.keys.sorted().filter { host in
                    guard let cfg = domains[host] as? [String: Any] else { return false }
                    return (cfg["NSExceptionAllowsInsecureHTTPLoads"] as? Bool) == true
                        || (cfg["NSThirdPartyExceptionAllowsInsecureHTTPLoads"] as? Bool) == true
                        || (cfg["NSTemporaryExceptionAllowsInsecureHTTPLoads"] as? Bool) == true
                }
                if !insecure.isEmpty {
                    findings.append(LCSecurityTriageFinding(id: "ats_exception_domains", category: "ATS", severity: .medium,
                        title: "ATS Insecure HTTP Domain Exceptions (\(insecure.count))", detail: insecure.prefix(12).joined(separator: ", ")))
                }
            }
        }
        if let urlTypes = plist["CFBundleURLTypes"] as? [[String: Any]] {
            let schemes = urlTypes.flatMap { ($0["CFBundleURLSchemes"] as? [String]) ?? [] }
            if !schemes.isEmpty {
                findings.append(LCSecurityTriageFinding(id: "info_url_schemes", category: "IPC/URL", severity: .info,
                    title: "Exported URL Schemes (\(schemes.count))", detail: schemes.prefix(16).map { "\($0)://" }.joined(separator: ", ")))
            }
        }
        if let queries = plist["LSApplicationQueriesSchemes"] as? [String], !queries.isEmpty {
            findings.append(LCSecurityTriageFinding(id: "info_queries_schemes", category: "IPC/URL", severity: .info,
                title: "LSApplicationQueriesSchemes (\(queries.count))", detail: queries.prefix(20).joined(separator: ", ")))
        }
        if let bgModes = plist["UIBackgroundModes"] as? [String], !bgModes.isEmpty {
            findings.append(LCSecurityTriageFinding(id: "info_bg_modes", category: "Capabilities", severity: .info,
                title: "Background Modes (\(bgModes.count))", detail: bgModes.joined(separator: ", ")))
        }
        let privacyKeys = plist.keys.filter { $0.hasPrefix("NS") && $0.hasSuffix("UsageDescription") }.sorted()
        if !privacyKeys.isEmpty {
            findings.append(LCSecurityTriageFinding(id: "info_privacy_keys", category: "Privacy", severity: .info,
                title: "Privacy Usage Descriptions (\(privacyKeys.count))", detail: privacyKeys.joined(separator: ", ")))
        }
    }

    private static func scanWeakCryptoSymbols(context: LCMachOParsedSliceContext, reader: LCBoundedFileReader) -> [String] {
        var found = Set<String>()
        let imports = Set(context.chainedFixups.importedSymbols)
        for item in weakCryptoCandidates where imports.contains(item.symbol) { found.insert(item.label) }
        if let strOff = context.strtabOffset, context.strtabSize > 0, strOff < context.overview.selectedSlice.size {
            let readLen = Int(min(UInt64(context.strtabSize), min(context.overview.selectedSlice.size - strOff, 4 * 1024 * 1024)))
            if let data = try? reader.readSliceData(sliceOffset: context.overview.selectedSlice.fileOffset,
                                                    sliceSize: context.overview.selectedSlice.size,
                                                    relativeOffset: strOff, count: readLen) {
                for item in weakCryptoCandidates where !found.contains(item.label) {
                    if data.range(of: Data(item.symbol.utf8)) != nil { found.insert(item.label) }
                }
            }
        }
        return found.sorted()
    }

    private static func scanTelemetryFrameworks(dylibs: [LCMachODylibDependency], bundleURL: URL?) -> [String] {
        var haystacks = dylibs.map { $0.path.lowercased() }
        if let bundleURL, let items = try? FileManager.default.contentsOfDirectory(atPath: bundleURL.appendingPathComponent("Frameworks").path) {
            haystacks.append(contentsOf: items.map { $0.lowercased() })
        }
        var detected = Set<String>()
        for entry in haystacks {
            for p in telemetryPatterns where entry.contains(p.needle) { detected.insert(p.label) }
        }
        return detected.sorted()
    }

    private static func computeSectionEntropies(context: LCMachOParsedSliceContext, reader: LCBoundedFileReader) -> [LCSectionEntropyEntry] {
        let sliceOff = context.overview.selectedSlice.fileOffset
        let sliceSize = context.overview.selectedSlice.size
        var entries: [LCSectionEntropyEntry] = []

        for seg in context.overview.segments where seg.name == "__TEXT" || seg.name.hasPrefix("__DATA") {
            for sec in seg.sections where sec.size > 0 && sec.fileOffset > 0 && sec.fileOffset < sliceSize {
                let sampleSize = min(sec.size, min(sliceSize - sec.fileOffset, maxEntropyBytesPerSection))
                guard sampleSize > 0 else { continue }
                var histogram = [UInt64](repeating: 0, count: 256)
                var totalRead: UInt64 = 0
                var cursor = sec.fileOffset

                while totalRead < sampleSize {
                    let toRead = Int(min(UInt64(entropyChunkSize), sampleSize - totalRead))
                    guard let chunk = try? reader.readSliceData(sliceOffset: sliceOff, sliceSize: sliceSize,
                                                                relativeOffset: cursor, count: toRead), !chunk.isEmpty else { break }
                    chunk.withUnsafeBytes { raw in
                        guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                        for i in 0..<chunk.count { histogram[Int(ptr[i])] &+= 1 }
                    }
                    totalRead &+= UInt64(chunk.count)
                    cursor &+= UInt64(chunk.count)
                }
                guard totalRead > 0 else { continue }
                let n = Double(totalRead)
                var entropy = 0.0
                for count in histogram where count > 0 {
                    let p = Double(count) / n
                    entropy -= p * log2(p)
                }
                entries.append(LCSectionEntropyEntry(
                    segmentName: sec.segmentName, sectionName: sec.sectionName, sizeBytes: sec.size,
                    entropyBitsPerByte: entropy, isHighEntropy: sec.size >= 1024 && entropy > highEntropyThreshold
                ))
            }
        }
        return entries.sorted { $0.entropyBitsPerByte > $1.entropyBitsPerByte }
    }
}
