//  LCSystemFairPlayEnvironment.swift
//  LiveContainerSwiftUI
//
//  Resolves and probes only App Groups actually granted to the running app.
//  fairplayd refuses app data containers but reads shared App Group containers,
//  so a writable group is a hard prerequisite for system FairPlay staging.

import Darwin
import Foundation

struct LCSystemFairPlayStaging: Sendable {
    let url: URL
    let group: String
    let source: String
    let resolvedSymbol: String
}

enum LCSystemFairPlayEnvironment {
    private static let workPrefix = ".lc-store-fairplay-"
    private static let probePrefix = ".lc-store-probe-"
    private static let maxProfileBytes = 4 * 1024 * 1024

    /// Returns effective, writable App Group candidates in resolution order.
    static func writableGroups() -> [(id: String, source: String, url: URL)] {
        var seen = Set<String>()
        var result: [(id: String, source: String, url: URL)] = []
        for candidate in candidateGroupIDs() {
            guard candidate.id.hasPrefix("group."), !candidate.id.contains("*"),
                  candidate.id.count <= 255, seen.insert(candidate.id).inserted,
                  let url = FileManager.default.containerURL(
                      forSecurityApplicationGroupIdentifier: candidate.id
                  ) else { continue }
            guard isWritableDirectory(url) else { continue }
            result.append((candidate.id, candidate.source, url))
        }
        return result
    }

    static func makeStagingDirectory(excluding: Set<String> = []) throws -> LCSystemFairPlayStaging {
        let candidates = writableGroups()
        guard let chosen = candidates.first(where: { !excluding.contains($0.id) }) else {
            throw LCFairPlayError.noWritableGroup
        }
        let work = chosen.url.appendingPathComponent(workPrefix + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: work,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o755]
            )
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutable = work
            try? mutable.setResourceValues(values)
            return LCSystemFairPlayStaging(
                url: work,
                group: chosen.id,
                source: chosen.source,
                resolvedSymbol: fairPlaySymbolDescription()
            )
        } catch {
            try? FileManager.default.removeItem(at: work)
            throw LCFairPlayError.appGroupUnavailable
        }
    }

    /// Redacted, credential-free environment report shown in the failure UI.
    static func describe() -> String {
        var lines = [
            "iOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "FairPlay entry: \(fairPlaySymbolDescription())"
        ]
        let candidates = candidateGroupIDs()
        if candidates.isEmpty {
            lines.append("App Groups: none in signed entitlements or provisioning profile")
        } else {
            var seen = Set<String>()
            for candidate in candidates where seen.insert(candidate.id).inserted {
                let writable = FileManager.default.containerURL(
                    forSecurityApplicationGroupIdentifier: candidate.id
                ).map(isWritableDirectory) ?? false
                lines.append("Group \(candidate.id) [\(candidate.source)] writable=\(writable)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func fairPlaySymbolDescription() -> String {
        // Darwin RTLD_DEFAULT == (void *)-2; imported as a pointer in Swift.
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2)
        return dlsym(defaultHandle, "mremap_encrypted") != nil
            ? "dyld symbol mremap_encrypted"
            : "raw syscall 489"
    }

    private static func isWritableDirectory(_ root: URL) -> Bool {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        let probe = root.appendingPathComponent(probePrefix + UUID().uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: probe, withIntermediateDirectories: false)
            try fm.removeItem(at: probe)
            return true
        } catch {
            try? fm.removeItem(at: probe)
            return false
        }
    }

    private static func candidateGroupIDs() -> [(id: String, source: String)] {
        var result: [(id: String, source: String)] = []
        if let infoGroups = Bundle.main.object(forInfoDictionaryKey: "FairPlayAppGroup") {
            let values = infoGroups as? [String] ?? [infoGroups as? String].compactMap { $0 }
            for id in values where !id.isEmpty { result.append((id, "Info.plist")) }
        }
        if let xml = getExecutableEntitlementXML(Bundle.main.executablePath),
           let data = xml.data(using: .utf8),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let groups = plist["com.apple.security.application-groups"] as? [String] {
            for id in groups where !id.isEmpty { result.append((id, "entitlements")) }
        }
        for id in profileGroupIDs() {
            result.append((id, "provisioning profile"))
        }
        return result
    }

    private static func profileGroupIDs() -> [String] {
        guard let profileURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: profileURL),
              data.count <= maxProfileBytes,
              let start = data.range(of: Data("<plist".utf8))?.lowerBound,
              let end = data.range(of: Data("</plist>".utf8))?.upperBound,
              end > start,
              let plist = try? PropertyListSerialization.propertyList(
                  from: data[start..<end], format: nil
              ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else {
            return []
        }
        return groups.filter { !$0.isEmpty }
    }
}
