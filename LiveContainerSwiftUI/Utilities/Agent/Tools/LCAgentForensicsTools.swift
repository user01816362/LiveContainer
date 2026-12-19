//
//  LCAgentForensicsTools.swift
//  LiveContainerSwiftUI
//
//  Read-only forensic Agent tools: Apple `.ips`/`.crash` report analyzer,
//  Mach-O & bundle security-posture auditor, and compiled/cross-platform
//  bundle resource inspector.
//

import Foundation

enum LCAgentForensicsTools {
    private static let maxOutputChars = 28_000
    private static let maxPlistReadBytes = 8 * 1024 * 1024

    // MARK: - Tool Definitions

    static var toolDefinitions: [LCAgentToolDefinition] {
        [
            LCAgentToolDefinition(
                name: "crash_report_analyze",
                description: "Analyze an Apple .ips JSON or legacy .crash report from a local path or pasted raw text. Matches binary UUIDs against installed LiveContainer apps and saved dumps, computes unslid vmaddr and Mach-O file offsets for crashing PC/LR and backtrace frames, symbolicates frames, and returns annotated ARM64 disassembly around the crashing PC.",
                inputSchema: schema(properties: [
                    "ips_path": prop("string", "Allowed local path to a .ips or .crash file inside Documents/, tmp/, AppGroup/, Modules/, or StudioProjects/."),
                    "raw_text": prop("string", "Pasted raw .ips JSON or legacy .crash text (used if ips_path is omitted)."),
                    "bundle_id": prop("string", "Optional bundle identifier or app name hint to prioritize local binary matching.")
                ], required: [])
            ),
            LCAgentToolDefinition(
                name: "binary_security_triage",
                description: "Run a read-only static security-posture and compatibility audit on an installed LiveContainer app or local .app/Mach-O binary: FairPlay encryption/SC_Info, arm64e PAC, PIE/ARC/Stack Canary/__RESTRICT/StackExec hardening, CMS X.509 signer certificates, CodeDirectory special-slot integrity, Info.plist ATS/URL schemes/background modes/privacy keys, entitlements risks, weak crypto APIs, telemetry SDKs, per-section Shannon entropy, and cross-platform framework stack detection.",
                inputSchema: schema(properties: [
                    "bundle_id": prop("string", "Bundle identifier or .app folder name of an installed LiveContainer app."),
                    "app_name": prop("string", "Display name of an installed LiveContainer app (alias: name)."),
                    "path": prop("string", "Allowed local path to an .app bundle, framework, dylib, or Mach-O binary (alias: source_path).")
                ], required: [])
            ),
            LCAgentToolDefinition(
                name: "bundle_resource_inspect",
                description: "Inspect compiled Apple resources and cross-platform artifacts inside an installed app bundle or allowed local path: Assets.car (BOMStore), compiled .nib (NIBArchive), React Native/Hermes bundles, Unity IL2CPP global-metadata.dat, Flutter AOT snapshots, Capacitor/Cordova, CoreData .momd, Realm/MMKV, embedded.mobileprovision (plist + CMS X.509 certs), and NSKeyedArchiver plists.",
                inputSchema: schema(properties: [
                    "bundle_id": prop("string", "Bundle identifier or .app folder name of an installed LiveContainer app."),
                    "app_name": prop("string", "Display name of an installed LiveContainer app (alias: name)."),
                    "path": prop("string", "Allowed local path to a bundle or resource file (alias: source_path)."),
                    "relative_path": prop("string", "Optional relative path inside the bundle (e.g. 'Assets.car', 'Main.storyboardc/View.nib', 'main.jsbundle', 'Data/Managed/Metadata/global-metadata.dat', 'embedded.mobileprovision')."),
                    "max_items": prop("integer", "Maximum extracted items to return (default 100, max 500).")
                ], required: [])
            )
        ]
    }

    // MARK: - Execution Entry Point

    static func execute(
        toolCall: LCAgentToolCall,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> LCAgentToolExecutionOutcome? {
        let args = toolCall.decodedArguments() ?? [:]
        switch toolCall.name {
        case "crash_report_analyze":
            return await executeCrashReportAnalyze(args: args, progressHandler: progressHandler)
        case "binary_security_triage":
            return await executeSecurityTriage(args: args, progressHandler: progressHandler)
        case "bundle_resource_inspect":
            return await executeBundleResourceInspect(args: args, progressHandler: progressHandler)
        default:
            return nil
        }
    }

    // MARK: - Tool Handlers

    private static func executeCrashReportAnalyze(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let ipsPath = stringArg(args, keys: ["ips_path", "path"])
        let rawText = stringArg(args, keys: ["raw_text", "crash_text"])
        let bundleHint = stringArg(args, keys: ["bundle_id", "app_name", "name"])
        guard !ipsPath.isEmpty || !rawText.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Provide either 'ips_path' or 'raw_text'.", isError: true)
        }
        do {
            var fileURL: URL?
            if !ipsPath.isEmpty {
                let resolved = try LCAgentBinaryPatchTools.resolveAllowedLocalPath(ipsPath, preferModules: false)
                if isBlockedCredentialFile(at: resolved) {
                    return LCAgentToolExecutionOutcome(
                        content: "Blocked access to signing credential file '\(resolved.lastPathComponent)'.",
                        isError: true
                    )
                }
                guard FileManager.default.fileExists(atPath: resolved.path) else {
                    return LCAgentToolExecutionOutcome(content: "Crash report file not found: '\(ipsPath)'.", isError: true)
                }
                try await LCAgentBinaryPatchTools.requireUnlockedIfPathInsideInstalledApp(resolved)
                fileURL = resolved
            }
            if let progressHandler { await progressHandler("Crash Forensics", "Matching UUIDs & symbolicating frames…") }
            let bundleURLs = await collectUnlockedInstalledBundleURLs(bundleHint: bundleHint)
            let dumpsRoot = LCPath.dumpsPath
            let hintOpt = bundleHint.isEmpty ? nil : bundleHint
            let chosenFileURL = fileURL

            let report = try await Task.detached(priority: .userInitiated) {
                if let chosenFileURL {
                    return try LCCrashReportAnalyzer.analyze(
                        fileURL: chosenFileURL, searchBundleURLs: bundleURLs, dumpsRootURL: dumpsRoot, bundleIDHint: hintOpt
                    )
                }
                return LCCrashReportAnalyzer.analyze(
                    rawText: rawText, searchBundleURLs: bundleURLs, dumpsRootURL: dumpsRoot, bundleIDHint: hintOpt
                )
            }.value
            return LCAgentToolExecutionOutcome(content: clampOutput(report.renderMarkdownReport()))
        } catch {
            return LCAgentToolExecutionOutcome(content: "Crash report analysis failed: \(error.localizedDescription)", isError: true)
        }
    }

    private static func executeSecurityTriage(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        do {
            let targetURL = try await resolveTargetURL(args: args)
            if let progressHandler { await progressHandler("Security Triage", "Auditing \(targetURL.lastPathComponent)…") }
            let report = try await Task.detached(priority: .userInitiated) { try LCMachOSecurityTriage.audit(url: targetURL) }.value
            return LCAgentToolExecutionOutcome(content: clampOutput(report.renderMarkdownReport()))
        } catch {
            return LCAgentToolExecutionOutcome(content: "Binary security triage failed: \(error.localizedDescription)", isError: true)
        }
    }

    private static func executeBundleResourceInspect(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let relPath = stringArg(args, keys: ["relative_path"])
        let maxItems = max(1, min(args["max_items"]?.intValue ?? 100, 500))
        do {
            let rootURL = try await resolveTargetURL(args: args)
            let inspectURL = relPath.isEmpty ? rootURL : try resolveSafeRelativeChild(relativePath: relPath, inside: rootURL)
            if isBlockedCredentialFile(at: rootURL) || isBlockedCredentialFile(at: inspectURL) {
                return LCAgentToolExecutionOutcome(
                    content: "Blocked access to signing credential file '\(inspectURL.lastPathComponent)'.",
                    isError: true
                )
            }
            if let progressHandler { await progressHandler("Resource Inspect", "Decoding \(inspectURL.lastPathComponent)…") }
            let output = try await Task.detached(priority: .userInitiated) { try Self.inspectResource(at: inspectURL, maxItems: maxItems) }.value
            return LCAgentToolExecutionOutcome(content: clampOutput(output))
        } catch {
            return LCAgentToolExecutionOutcome(content: "Bundle resource inspection failed: \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Resource Inspection Engine

    private static func inspectResource(at url: URL, maxItems: Int) throws -> String {
        if isBlockedCredentialFile(at: url) {
            throw makeError(403, "Blocked access to signing credential file '\(url.lastPathComponent)'.")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw makeError(404, "Resource not found at '\(url.lastPathComponent)'.")
        }
        if isDir.boolValue {
            if let direct = LCCrossPlatformInspectors.inspectFile(at: url) {
                return formatReport(direct, targetName: url.lastPathComponent, maxItems: maxItems)
            }
            let frameworks = LCCrossPlatformInspectors.inspectBundleFrameworks(at: url)
            let notable = discoverNotableResources(in: url, limit: 60)
            var lines = ["# Bundle Resource Overview — \(url.lastPathComponent)", ""]
            if frameworks.isEmpty {
                lines.append("## Runtime Frameworks\n- Native iOS (Swift/Objective-C) — no Flutter/React Native/Unity/Capacitor runtime detected.")
            } else {
                lines.append("## Detected Runtime / Cross-Platform Artifacts (\(frameworks.count))")
                for rep in frameworks {
                    lines.append("### \(rep.format)\n- **Summary**: \(rep.summary)")
                    for (k, v) in rep.metadata.sorted(by: { $0.key < $1.key }) { lines.append("- **\(k)**: `\(v)`") }
                    if !rep.items.isEmpty {
                        lines.append("- **Sample Items** (\(rep.items.count)): " + rep.items.prefix(15).map { "`\($0)`" }.joined(separator: ", "))
                    }
                }
            }
            if !notable.isEmpty {
                lines.append("\n## Inspectable Resources (\(notable.count))")
                for rel in notable { lines.append("- `\(rel)`") }
            }
            return lines.joined(separator: "\n")
        }

        if url.pathExtension.lowercased() == "mobileprovision" { return try inspectMobileProvision(at: url) }
        if let cp = LCCrossPlatformInspectors.inspectFile(at: url) {
            return formatReport(cp, targetName: url.lastPathComponent, maxItems: maxItems)
        }
        if let compiled = LCCompiledResourceDecoders.inspectCompiledResource(at: url, maxItems: maxItems) {
            return formatReport(compiled, targetName: url.lastPathComponent, maxItems: maxItems)
        }
        if let plistReport = tryInspectPlistOrKeyedArchive(at: url) { return plistReport }
        if let reader = try? LCBoundedFileReader(url: url), reader.fileSize <= 2 * 1024 * 1024,
           let raw = try? reader.readData(offset: 0, count: Int(reader.fileSize)) {
            let certs = LCMachOCMSParser.parseCMSCertificates(from: raw)
            if !certs.isEmpty { return formatCertificatesReport(title: url.lastPathComponent, certs: certs) }
        }
        return "No specialized binary decoder matched '\(url.lastPathComponent)'. Supported: Assets.car, .nib, main.jsbundle/.hbc, global-metadata.dat, Flutter snapshots, CoreData .momd, Realm/MMKV, .zst/.deb, embedded.mobileprovision, X.509/CMS, and NSKeyedArchiver plists."
    }

    private static func inspectMobileProvision(at url: URL) throws -> String {
        let reader = try LCBoundedFileReader(url: url)
        let data = try reader.readData(offset: 0, count: Int(min(reader.fileSize, UInt64(maxPlistReadBytes))))
        let certs = LCMachOCMSParser.parseCMSCertificates(from: data)
        var lines = ["# Provisioning Profile — \(url.lastPathComponent)", ""]
        if let start = data.range(of: Data("<plist".utf8)),
           let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
           let plist = try? PropertyListSerialization.propertyList(from: Data(data[start.lowerBound..<end.upperBound]), format: nil) as? [String: Any] {
            let iso = ISO8601DateFormatter()
            for key in ["Name", "AppIDName", "TeamName", "UUID", "ProvisionsAllDevices"] {
                if let val = plist[key] { lines.append("- **\(key)**: `\(val)`") }
            }
            if let teams = plist["TeamIdentifier"] as? [String] { lines.append("- **TeamIdentifier**: `\(teams.joined(separator: ", "))`") }
            if let d = plist["CreationDate"] as? Date { lines.append("- **CreationDate**: `\(iso.string(from: d))`") }
            if let d = plist["ExpirationDate"] as? Date { lines.append("- **ExpirationDate**: `\(iso.string(from: d))`") }
            if let devs = plist["ProvisionedDevices"] as? [String] { lines.append("- **ProvisionedDevices**: \(devs.count) device(s)") }
            if let ents = plist["Entitlements"] as? [String: Any], !ents.isEmpty {
                lines.append("\n## Profile Entitlements (\(ents.count))")
                for key in ents.keys.sorted() { lines.append("- `\(key)` = `\(summarizeValue(ents[key]))`") }
            }
        }
        if !certs.isEmpty { lines.append("\n" + formatCertificatesReport(title: "CMS Signer Certificates", certs: certs)) }
        return lines.joined(separator: "\n")
    }

    private static func tryInspectPlistOrKeyedArchive(at url: URL) -> String? {
        guard let reader = try? LCBoundedFileReader(url: url), reader.fileSize > 0,
              reader.fileSize <= UInt64(maxPlistReadBytes),
              let data = try? reader.readData(offset: 0, count: Int(reader.fileSize)),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) else { return nil }
        let isKeyed = LCKeyedArchiverDecoder.isKeyedArchive(plist)
        let targetObj = isKeyed ? LCKeyedArchiverDecoder.unwrap(plist, maxDepth: 12) : plist
        let jsonSafe = sanitizeForJSON(targetObj, depth: 0)
        let rendered: String = {
            if JSONSerialization.isValidJSONObject(jsonSafe),
               let jsonData = try? JSONSerialization.data(withJSONObject: jsonSafe, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
               let jsonStr = String(data: jsonData, encoding: .utf8) { return jsonStr }
            return String(describing: targetObj)
        }()
        return "# \(isKeyed ? "NSKeyedArchiver Unwrapped" : "Property List") — \(url.lastPathComponent)\n\n```json\n\(String(rendered.prefix(24_000)))\n```"
    }

    private static func formatReport(_ report: LCResourceInspectionReport, targetName: String, maxItems: Int) -> String {
        var lines = ["# \(report.format) — \(targetName)", "", "- **Summary**: \(report.summary)"]
        if !report.metadata.isEmpty {
            lines.append("\n## Metadata")
            for (k, v) in report.metadata.sorted(by: { $0.key < $1.key }) { lines.append("- **\(k)**: `\(v)`") }
        }
        if !report.items.isEmpty {
            lines.append("\n## Extracted Items (\(min(report.items.count, maxItems)) of \(report.items.count))")
            for item in report.items.prefix(maxItems) { lines.append("- `\(item)`") }
        }
        return lines.joined(separator: "\n")
    }

    private static func formatCertificatesReport(title: String, certs: [LCMachOCMSSignerCert]) -> String {
        var lines = ["## \(title) (\(certs.count))"]
        for c in certs {
            let org = c.organization.map { " | Org: \($0)" } ?? ""
            let ou = c.organizationalUnit.map { " | OU: \($0)" } ?? ""
            let valid = (c.notBefore != nil || c.notAfter != nil) ? " | Valid: \(c.notBefore ?? "?") -> \(c.notAfter ?? "?")" : ""
            lines.append("- **\(c.commonName)**\(org)\(ou)\(valid) | SHA256: `\(c.sha256Fingerprint)`")
        }
        return lines.joined(separator: "\n")
    }

    private static func discoverNotableResources(in bundleURL: URL, limit: Int) -> [String] {
        let rootPrefix = bundleURL.path.hasSuffix("/") ? bundleURL.path : bundleURL.path + "/"
        let exts: Set<String> = ["car", "nib", "storyboardc", "momd", "mobileprovision", "jsbundle", "hbc", "realm", "plist"]
        let names: Set<String> = ["global-metadata.dat", "assets.car", "embedded.mobileprovision", "info.plist"]
        var found: [String] = []
        guard let enumerator = FileManager.default.enumerator(at: bundleURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
        for case let itemURL as URL in enumerator {
            if found.count >= limit { break }
            let ext = itemURL.pathExtension.lowercased()
            if exts.contains(ext) || names.contains(itemURL.lastPathComponent.lowercased()) {
                found.append(itemURL.path.hasPrefix(rootPrefix) ? String(itemURL.path.dropFirst(rootPrefix.count)) : itemURL.lastPathComponent)
                if ext == "momd" { enumerator.skipDescendants() }
            }
        }
        return found.sorted()
    }

    // MARK: - Target Resolution & Containment Helpers

    private static func resolveTargetURL(args: [String: LCJSONValue]) async throws -> URL {
        let rawPath = stringArg(args, keys: ["path", "source_path"])
        let bundleId = stringArg(args, keys: ["bundle_id"])
        let appName = stringArg(args, keys: ["app_name", "name"])
        if !rawPath.isEmpty {
            let resolved = try LCAgentBinaryPatchTools.resolveAllowedLocalPath(rawPath, preferModules: false)
            guard FileManager.default.fileExists(atPath: resolved.path) else { throw makeError(404, "Path not found: '\(rawPath)'.") }
            try await LCAgentBinaryPatchTools.requireUnlockedIfPathInsideInstalledApp(resolved)
            return resolved
        }
        return try await lookupInstalledAppBundleURL(bundleId: bundleId, appName: appName)
    }

    @MainActor
    private static func lookupInstalledAppBundleURL(bundleId: String, appName: String) async throws -> URL {
        guard !bundleId.isEmpty || !appName.isEmpty else { throw makeError(400, "Provide 'bundle_id', 'app_name', or 'path'.") }
        let model = DataManager.shared.model
        let candidates = model.apps + model.arm32EmuApps + (model.isHiddenAppUnlocked ? model.hiddenApps : [])
        let matched: LCAppModel? = !bundleId.isEmpty ? {
            let stripped = bundleId.hasSuffix(".app") ? String(bundleId.dropLast(4)) : bundleId
            return candidates.first { $0.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame }
                ?? candidates.first { $0.appInfo.relativeBundlePath?.caseInsensitiveCompare(bundleId) == .orderedSame }
                ?? candidates.first { ($0.appInfo.relativeBundlePath ?? "").replacingOccurrences(of: ".app", with: "").caseInsensitiveCompare(stripped) == .orderedSame }
                ?? candidates.first { $0.bundleIdentifier.localizedCaseInsensitiveContains(bundleId) }
        }() : {
            candidates.first { $0.displayName.caseInsensitiveCompare(appName) == .orderedSame }
                ?? candidates.first { $0.displayName.localizedCaseInsensitiveContains(appName) }
        }()
        guard let app = matched else { throw makeError(404, "Installed app not found for bundle_id='\(bundleId)' app_name='\(appName)'.") }
        try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
            throw makeError(404, "Installed app '\(app.displayName)' has no bundle path on disk.")
        }
        return URL(fileURLWithPath: bundlePath, isDirectory: true)
    }

    @MainActor
    private static func collectUnlockedInstalledBundleURLs(bundleHint: String) -> [URL] {
        let model = DataManager.shared.model
        let apps = model.apps + model.arm32EmuApps + (model.isHiddenAppUnlocked ? model.hiddenApps : [])
        var urls: [URL] = []
        for app in apps {
            if (app.uiIsLocked || app.uiIsHidden) && !model.isHiddenAppUnlocked { continue }
            guard let path = app.appInfo.bundlePath(), !path.isEmpty else { continue }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            if !bundleHint.isEmpty && (app.bundleIdentifier.localizedCaseInsensitiveContains(bundleHint) || app.displayName.localizedCaseInsensitiveContains(bundleHint)) {
                urls.insert(url, at: 0)
            } else { urls.append(url) }
        }
        return urls
    }

    private static func resolveSafeRelativeChild(relativePath: String, inside rootURL: URL) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.contains("\\"), !trimmed.contains("\0"),
              !trimmed.split(separator: "/").contains("..") else {
            throw makeError(400, "Blocked unsafe relative_path: '\(relativePath)'.")
        }
        let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        let candidate = rootURL.appendingPathComponent(trimmed).resolvingSymlinksInPath().standardizedFileURL
        guard candidate.path == canonicalRoot || candidate.path.hasPrefix(rootPrefix) else {
            throw makeError(403, "Resolved relative_path escapes the target bundle.")
        }
        return candidate
    }

    private static func isBlockedCredentialFile(at url: URL) -> Bool {
        let candidates = [url, url.resolvingSymlinksInPath().standardizedFileURL]
        for candidate in candidates {
            let name = candidate.lastPathComponent.lowercased()
            let ext = candidate.pathExtension.lowercased()
            if ext == "p12" || ext == "pfx" {
                return true
            }
            if name == "pass.txt"
                || name.hasPrefix("certpassword")
                || name.hasPrefix("cert_password")
                || name.hasPrefix("certificatepassword") {
                return true
            }
        }
        return false
    }

    // MARK: - Formatting & Schema Helpers

    private static func makeError(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "LCAgentForensicsTools", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func sanitizeForJSON(_ obj: Any, depth: Int) -> Any {
        guard depth < 12 else { return String(describing: obj) }
        switch obj {
        case let dict as [String: Any]:
            var out: [String: Any] = [:]
            for (k, v) in dict.prefix(128) { out[k] = sanitizeForJSON(v, depth: depth + 1) }
            return out
        case let arr as [Any]: return arr.prefix(128).map { sanitizeForJSON($0, depth: depth + 1) }
        case let date as Date: return ISO8601DateFormatter().string(from: date)
        case let data as Data: return "<Data \(data.count) bytes>"
        case let s as String: return s
        case let n as NSNumber: return n
        default: return String(describing: obj)
        }
    }

    private static func summarizeValue(_ obj: Any?) -> String {
        switch obj {
        case let b as Bool: return b ? "true" : "false"
        case let s as String: return s
        case let n as NSNumber:
            return CFGetTypeID(n) == CFBooleanGetTypeID() ? (n.boolValue ? "true" : "false") : n.stringValue
        case let arr as [Any]: return arr.map { summarizeValue($0) }.joined(separator: ", ")
        case let dict as [String: Any]: return "{\(dict.count) keys}"
        default: return ""
        }
    }

    private static func stringArg(_ args: [String: LCJSONValue], keys: [String]) -> String {
        for key in keys {
            if let v = args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { return v }
        }
        return ""
    }

    private static func clampOutput(_ text: String) -> String {
        text.count > maxOutputChars ? String(text.prefix(maxOutputChars)) + "\n\n… (output truncated at \(maxOutputChars) chars)" : text
    }

    private static func prop(_ type: String, _ description: String) -> LCJSONValue {
        .object(["type": .string(type), "description": .string(description)])
    }

    private static func schema(properties: [String: LCJSONValue], required: [String]) -> [String: LCJSONValue] {
        ["type": .string("object"), "properties": .object(properties), "required": .array(required.map { .string($0) })]
    }
}
