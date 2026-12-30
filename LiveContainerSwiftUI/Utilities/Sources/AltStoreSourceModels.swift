//
//  AltStoreSourceModels.swift
//  LiveContainerSwiftUI
//
//  AltStore source feed models, update candidates, and JSON response types.
//

import Foundation
import SwiftUI

struct AltStoreSourceAppVersion: Identifiable, Hashable, Sendable {
    let id = UUID()
    let version: String
    let buildVersion: String?
    let releaseDate: Date?
    let localizedDescription: String?
    let downloadURL: URL
    let size: Int64?
    let minOSVersion: String?
}

struct AltStoreSourceApp: Identifiable, Hashable, Sendable {
    let id = UUID()
    let name: String
    let bundleIdentifier: String
    let developerName: String?
    let subtitle: String?
    let description: String?
    let iconURL: URL?
    let tintColor: Color?
    let screenshots: [URL]
    let versions: [AltStoreSourceAppVersion]
    let latestVersion: AltStoreSourceAppVersion?
    let isBeta: Bool
}

struct AltStoreSource: Identifiable, Hashable, Sendable {
    let id = UUID()
    let name: String
    let identifier: String?
    let subtitle: String?
    let description: String?
    let iconURL: URL?
    let headerURL: URL?
    let tintColor: Color?
    let website: URL?
    let apps: [AltStoreSourceApp]
}

struct LCAppUpdateCandidate: Identifiable, Hashable, Sendable {
    let id: String
    let installedApp: LCAppModel
    let sourceURL: URL
    let sourceName: String
    let sourceApp: AltStoreSourceApp
    let latestVersion: AltStoreSourceAppVersion
    let currentDisplayVersion: String

    var latestDisplayVersion: String {
        if let build = latestVersion.buildVersion, !build.isEmpty {
            return "\(latestVersion.version) (\(build))"
        }
        return latestVersion.version
    }

    var updateKey: String {
        "\(latestVersion.version)#\(latestVersion.buildVersion ?? "")"
    }
}

struct AltStoreSourceResponse: Decodable, Sendable {
    let name: String?
    let identifier: String?
    let subtitle: String?
    let description: String?
    let iconURL: String?
    let headerURL: String?
    let tintColor: String?
    let website: String?
    let apps: [AltStoreSourceAppResponse]?
}

struct AltStoreSourceAppResponse: Decodable, Sendable {
    let beta: Bool?
    let name: String?
    let bundleIdentifier: String?
    let developerName: String?
    let subtitle: String?
    let version: String?
    let buildVersion: String?
    let versionDate: String?
    let versionDescription: String?
    let downloadURL: String?
    let size: Int64?
    let minOSVersion: String?
    let localizedDescription: String?
    let iconURL: String?
    let tintColor: String?
    let screenshotURLs: [String]?
    let versions: [AltStoreSourceAppVersionResponse]?

    enum CodingKeys: String, CodingKey {
        case beta, name, bundleIdentifier, developerName, subtitle
        case version, buildVersion, buildNumber
        case versionDate, versionDescription, downloadURL, size, minOSVersion
        case localizedDescription, iconURL, tintColor, screenshotURLs, versions
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        beta = try container.decodeIfPresent(Bool.self, forKey: .beta)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        bundleIdentifier = try container.decodeIfPresent(String.self, forKey: .bundleIdentifier)
        developerName = try container.decodeIfPresent(String.self, forKey: .developerName)
        subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
        version = try container.decodeIfPresent(String.self, forKey: .version)
        buildVersion = container.lcDecodeFlexibleString(forKey: .buildVersion)
            ?? container.lcDecodeFlexibleString(forKey: .buildNumber)
        versionDate = try container.decodeIfPresent(String.self, forKey: .versionDate)
        versionDescription = try container.decodeIfPresent(String.self, forKey: .versionDescription)
        downloadURL = try container.decodeIfPresent(String.self, forKey: .downloadURL)
        size = container.lcDecodeFlexibleInt64(forKey: .size)
        minOSVersion = container.lcDecodeFlexibleString(forKey: .minOSVersion)
        localizedDescription = try container.decodeIfPresent(String.self, forKey: .localizedDescription)
        iconURL = try container.decodeIfPresent(String.self, forKey: .iconURL)
        tintColor = try container.decodeIfPresent(String.self, forKey: .tintColor)
        screenshotURLs = try container.decodeIfPresent([String].self, forKey: .screenshotURLs)
        versions = try container.decodeIfPresent([AltStoreSourceAppVersionResponse].self, forKey: .versions)
    }
}

struct AltStoreSourceAppVersionResponse: Decodable, Sendable {
    let version: String?
    let buildVersion: String?
    let date: String?
    let localizedDescription: String?
    let downloadURL: String?
    let size: Int64?
    let minOSVersion: String?

    enum CodingKeys: String, CodingKey {
        case version
        case buildVersion
        case buildNumber
        case date
        case localizedDescription
        case downloadURL
        case size
        case minOSVersion
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(String.self, forKey: .version)
        buildVersion = container.lcDecodeFlexibleString(forKey: .buildVersion)
            ?? container.lcDecodeFlexibleString(forKey: .buildNumber)
        date = try container.decodeIfPresent(String.self, forKey: .date)
        localizedDescription = try container.decodeIfPresent(String.self, forKey: .localizedDescription)
        downloadURL = try container.decodeIfPresent(String.self, forKey: .downloadURL)
        size = container.lcDecodeFlexibleInt64(forKey: .size)
        minOSVersion = container.lcDecodeFlexibleString(forKey: .minOSVersion)
    }
}

private extension KeyedDecodingContainer {
    func lcDecodeFlexibleString(forKey key: K) -> String? {
        if let str = try? decodeIfPresent(String.self, forKey: key) {
            return str
        }
        if let num = try? decodeIfPresent(Int.self, forKey: key) {
            return String(num)
        }
        return nil
    }

    func lcDecodeFlexibleInt64(forKey key: K) -> Int64? {
        if let num = try? decodeIfPresent(Int64.self, forKey: key) {
            return num
        }
        if let str = try? decodeIfPresent(String.self, forKey: key) {
            return Int64(str.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }
}
