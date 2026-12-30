//
//  AltStoreSourceLoader.swift
//  LiveContainerSwiftUI
//
//  Conditional HTTP source feed loader, JSON decoder, and downsampled icon cache.
//

import Foundation
import ImageIO
import os
import SwiftUI
import UIKit

enum AltStoreSourceLoader {
    enum ConditionalFetchResult: Sendable {
        case updated(AltStoreSource, Data, etag: String?, lastModified: String?)
        case notModified(etag: String?, lastModified: String?)
    }

    private enum DateParsing {
        private static let lock = NSLock()
        private nonisolated(unsafe) static let isoFormatter = ISO8601DateFormatter()
        private nonisolated(unsafe) static let fractionalISOFormatter: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
        private static let shortFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd"
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            return formatter
        }()

        static func parse(_ value: String?) -> Date? {
            guard let value, !value.isEmpty else { return nil }
            return lock.withLock {
                if let isoDate = isoFormatter.date(from: value) {
                    return isoDate
                }
                if let fractionalDate = fractionalISOFormatter.date(from: value) {
                    return fractionalDate
                }
                return shortFormatter.date(from: value)
            }
        }
    }

    static func load(from url: URL) async throws -> (AltStoreSource, Data) {
        let (data, response) = try await URLSession.shared.data(from: url)
        if let httpResponse = response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            throw NSError(domain: "AltStoreSource", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpResponse.statusCode)"])
        }
        let source = try decode(from: data, baseURL: url)
        return (source, data)
    }

    static func loadConditional(
        from url: URL,
        etag: String?,
        lastModified: String?,
        hasCachedData: Bool
    ) async throws -> ConditionalFetchResult {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if hasCachedData {
            if let etag, !etag.isEmpty {
                request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            if let lastModified, !lastModified.isEmpty {
                request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
            }
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        if let httpResponse = response as? HTTPURLResponse {
            let responseETag = httpResponse.value(forHTTPHeaderField: "ETag")
            let responseLastModified = httpResponse.value(forHTTPHeaderField: "Last-Modified")
            if httpResponse.statusCode == 304 && hasCachedData {
                return .notModified(etag: responseETag, lastModified: responseLastModified)
            }
            if !(200...299).contains(httpResponse.statusCode) {
                throw NSError(
                    domain: "AltStoreSource",
                    code: httpResponse.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpResponse.statusCode)"]
                )
            }
            let source = try decode(from: data, baseURL: url)
            return .updated(source, data, etag: responseETag, lastModified: responseLastModified)
        }
        let source = try decode(from: data, baseURL: url)
        return .updated(source, data, etag: nil, lastModified: nil)
    }

    static func decode(from data: Data, baseURL: URL) throws -> AltStoreSource {
        try decodeSource(from: data, baseURL: baseURL)
    }

    private static func decodeSource(from data: Data, baseURL: URL) throws -> AltStoreSource {
        let decoder = JSONDecoder()
        let response = try decoder.decode(AltStoreSourceResponse.self, from: data)
        guard let name = response.name else {
            throw NSError(domain: "AltStoreSource", code: 0, userInfo: [NSLocalizedDescriptionKey: "lc.sources.error.malformed".loc])
        }
        let apps = (response.apps ?? []).compactMap { appResponse in
            buildApp(
                from: appResponse,
                baseURL: baseURL,
                fallbackTint: response.tintColor
            )
        }
        return AltStoreSource(
            name: name,
            identifier: response.identifier,
            subtitle: response.subtitle,
            description: response.description,
            iconURL: url(for: response.iconURL, baseURL: baseURL),
            headerURL: url(for: response.headerURL, baseURL: baseURL),
            tintColor: color(from: response.tintColor),
            website: url(for: response.website, baseURL: baseURL),
            apps: apps
        )
    }

    private static func buildApp(
        from response: AltStoreSourceAppResponse,
        baseURL: URL,
        fallbackTint: String?
    ) -> AltStoreSourceApp? {
        guard let name = response.name,
              let bundleIdentifier = response.bundleIdentifier else {
            return nil
        }

        let parsedVersions = buildVersions(from: response, baseURL: baseURL)
        let resolvedVersions: [AltStoreSourceAppVersion]
        if !parsedVersions.isEmpty {
            resolvedVersions = parsedVersions.sorted { lhs, rhs in
                let cmp = LCVersionComparator.compareForSorting(lhs.version, build: lhs.buildVersion, to: rhs.version, build: rhs.buildVersion)
                if cmp != .orderedSame {
                    return cmp == .orderedDescending
                }
                let lDate = lhs.releaseDate ?? .distantPast
                let rDate = rhs.releaseDate ?? .distantPast
                if lDate != rDate {
                    return lDate > rDate
                }
                return lhs.downloadURL.absoluteString < rhs.downloadURL.absoluteString
            }
        } else if let legacy = buildLegacyVersion(from: response, baseURL: baseURL) {
            resolvedVersions = [legacy]
        } else {
            resolvedVersions = []
        }

        return AltStoreSourceApp(
            name: name,
            bundleIdentifier: bundleIdentifier,
            developerName: response.developerName,
            subtitle: response.subtitle,
            description: response.localizedDescription ?? response.versionDescription,
            iconURL: url(for: response.iconURL, baseURL: baseURL),
            tintColor: color(from: response.tintColor ?? fallbackTint),
            screenshots: (response.screenshotURLs ?? []).compactMap { url(for: $0, baseURL: baseURL) },
            versions: resolvedVersions,
            latestVersion: resolvedVersions.first,
            isBeta: response.beta ?? false
        )
    }

    private static func buildVersions(
        from response: AltStoreSourceAppResponse,
        baseURL: URL
    ) -> [AltStoreSourceAppVersion] {
        guard let versions = response.versions else { return [] }
        return versions.compactMap { version in
            guard let versionString = version.version,
                  let downloadURLString = version.downloadURL,
                  let downloadURL = url(for: downloadURLString, baseURL: baseURL) else {
                return nil
            }
            return AltStoreSourceAppVersion(
                version: versionString,
                buildVersion: version.buildVersion,
                releaseDate: DateParsing.parse(version.date),
                localizedDescription: version.localizedDescription,
                downloadURL: downloadURL,
                size: version.size,
                minOSVersion: version.minOSVersion
            )
        }
    }

    private static func buildLegacyVersion(
        from response: AltStoreSourceAppResponse,
        baseURL: URL
    ) -> AltStoreSourceAppVersion? {
        guard let versionString = response.version,
              let downloadURLString = response.downloadURL,
              let downloadURL = url(for: downloadURLString, baseURL: baseURL) else {
            return nil
        }
        return AltStoreSourceAppVersion(
            version: versionString,
            buildVersion: response.buildVersion,
            releaseDate: DateParsing.parse(response.versionDate),
            localizedDescription: response.versionDescription ?? response.localizedDescription,
            downloadURL: downloadURL,
            size: response.size,
            minOSVersion: response.minOSVersion
        )
    }

    private static func url(for string: String?, baseURL: URL) -> URL? {
        guard let string = string, !string.isEmpty else { return nil }
        if let absoluteURL = URL(string: string), absoluteURL.scheme != nil {
            return absoluteURL
        }
        return URL(string: string, relativeTo: baseURL)?.absoluteURL
    }

    private static func color(from hex: String?) -> Color? {
        guard let hex = hex else { return nil }
        return Color(hexString: hex)
    }
}

final class LCSourceIconCache: @unchecked Sendable {
    static let shared = LCSourceIconCache()

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 250
        c.totalCostLimit = 16 * 1024 * 1024
        return c
    }()
    private let inFlightLock = OSAllocatedUnfairLock<[String: Task<UIImage?, Never>]>(initialState: [:])

    private init() {}

    func cacheKey(for url: URL, maxPixelSize: Int) -> String {
        "\(url.absoluteString)@\(maxPixelSize)"
    }

    func cachedImage(for url: URL, maxPixelSize: Int) -> UIImage? {
        cache.object(forKey: cacheKey(for: url, maxPixelSize: maxPixelSize) as NSString)
    }

    func loadImage(for url: URL, maxPixelSize: Int) async -> UIImage? {
        let key = cacheKey(for: url, maxPixelSize: maxPixelSize)
        if let existing = cache.object(forKey: key as NSString) {
            return existing
        }

        let task: Task<UIImage?, Never> = inFlightLock.withLock { map in
            if let existingTask = map[key] {
                return existingTask
            }
            let created = Task.detached(priority: .utility) { [weak self] () -> UIImage? in
                defer {
                    self?.inFlightLock.withLock { _ = $0.removeValue(forKey: key) }
                }
                guard let (data, response) = try? await URLSession.shared.data(from: url) else {
                    return nil
                }
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    return nil
                }
                guard let cgImage = Self.downsample(data: data, maxPixelSize: maxPixelSize) else {
                    return nil
                }
                let cost = max(1, cgImage.bytesPerRow * cgImage.height)
                let image = UIImage(cgImage: cgImage)
                self?.cache.setObject(image, forKey: key as NSString, cost: cost)
                return image
            }
            map[key] = created
            return created
        }

        return await task.value
    }

    private static func downsample(data: Data, maxPixelSize: Int) -> CGImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let imageSource = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let downsampleOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(16, maxPixelSize)
        ]
        return CGImageSourceCreateThumbnailAtIndex(imageSource, 0, downsampleOptions as CFDictionary)
    }
}
