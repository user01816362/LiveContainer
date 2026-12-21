//  LCSystemFairPlayEnvironment.swift
//  LiveContainerSwiftUI
//
//  Resolves only App Groups present in the running app's signed entitlements.

import Foundation

enum LCSystemFairPlayEnvironment {
    private static let workPrefix = ".lc-store-fairplay-"

    static func makeStagingDirectory() throws -> URL {
        let group = try authorizedGroupContainer()
        let work = group.appendingPathComponent(workPrefix + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: work,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete, .posixPermissions: 0o700],
                ofItemAtPath: work.path
            )
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutable = work
            try? mutable.setResourceValues(values)
            return work
        } catch {
            try? FileManager.default.removeItem(at: work)
            throw LCFairPlayError.appGroupUnavailable
        }
    }

    private static func authorizedGroupContainer() throws -> URL {
        guard let executable = Bundle.main.executablePath,
              let entitlementXML = getExecutableEntitlementXML(executable),
              let data = entitlementXML.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let groups = plist["com.apple.security.application-groups"] as? [String] else {
            throw LCFairPlayError.appGroupUnavailable
        }

        let candidates = Array(Set(groups)).filter {
            $0.hasPrefix("group.") && !$0.contains("*") && $0.count <= 255
        }.sorted { lhs, rhs in
            let lhsPrivate = lhs.localizedCaseInsensitiveContains("livecontainer")
            let rhsPrivate = rhs.localizedCaseInsensitiveContains("livecontainer")
            if lhsPrivate != rhsPrivate { return lhsPrivate }
            return lhs < rhs
        }

        for identifier in candidates {
            guard let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: identifier
            ) else { continue }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: container.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }
            return container
        }
        throw LCFairPlayError.appGroupUnavailable
    }
}
