//
//  LCLinuxRegistryCatalog.swift
//  LiveContainerSwiftUI
//
//  Fetches available linux/arm64 OCI tags for the built-in Linux distro catalog
//  so users can pick a specific release (e.g. ubuntu:26.10 instead of 24.04).
//

import Foundation

struct LCLinuxImageTag: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let sizeMB: Int?
    let updatedAt: Date?

    var displaySubtitle: String {
        var parts: [String] = []
        if let sizeMB {
            parts.append("~\(sizeMB) MB")
        }
        if let updatedAt {
            parts.append(updatedAt.formatted(date: .abbreviated, time: .omitted))
        }
        return parts.joined(separator: " · ")
    }
}

enum LCLinuxRegistryCatalog {
    private struct TagPage: Decodable {
        let results: [TagEntry]
    }

    private struct TagEntry: Decodable {
        let name: String
        let fullSize: Int64?
        let lastUpdated: String?
        let images: [ImageInfo]?

        enum CodingKeys: String, CodingKey {
            case name
            case fullSize = "full_size"
            case lastUpdated = "last_updated"
            case images
        }
    }

    private struct ImageInfo: Decodable {
        let architecture: String?
        let os: String?
    }

    /// Docker Hub repositories backing the static distro presets.
    static func dockerHubRepository(for distro: LCLinuxDistroID) -> String? {
        switch distro {
        case .ubuntu: "library/ubuntu"
        case .debian: "library/debian"
        case .alpine: "library/alpine"
        case .arch: "library/archlinux"
        case .fedora: "library/fedora"
        case .kali: "kalilinux/kali-rolling"
        case .nixos: "nixos/nix"
        case .voidLinux, .customOCI, .customArchive: nil
        }
    }

    static func reference(distro: LCLinuxDistroID, tag: String) -> String {
        guard let repo = dockerHubRepository(for: distro) else { return "docker.io/\(tag)" }
        return "docker.io/\(repo):\(tag)"
    }

    /// Fetches arm64 tags from Docker Hub's public v2 API, newest/version-first.
    /// Falls back to an empty result on network or rate-limit failures so the
    /// caller can keep the static default tag.
    enum FetchError: LocalizedError {
        case requestFailed(URL, String)
        case httpStatus(URL, Int)
        case decodeFailed(URL, String)

        var errorDescription: String? {
            switch self {
            case let .requestFailed(url, detail):
                return "Couldn't reach \(url.deletingLastPathComponent().lastPathComponent): \(detail)"
            case let .httpStatus(url, code):
                return "\(url.deletingLastPathComponent().lastPathComponent) returned HTTP \(code). The default tag remains available."
            case let .decodeFailed(url, detail):
                return "Couldn't read the version list from \(url.deletingLastPathComponent().lastPathComponent): \(detail)"
            }
        }
    }

    static func fetchTags(for distro: LCLinuxDistroID, search: String = "") async throws -> [LCLinuxImageTag] {
        guard let repo = dockerHubRepository(for: distro) else { return [] }
        let trimmed = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var components = URLComponents(string: "https://hub.docker.com/v2/repositories/\(repo)/tags")!
        components.queryItems = [
            URLQueryItem(name: "page_size", value: "100"),
            URLQueryItem(name: "ordering", value: "last_updated")
        ]
        if !trimmed.isEmpty {
            components.queryItems?.append(URLQueryItem(name: "name", value: trimmed))
        }
        guard let url = components.url else { return [] }

        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("LiveContainerStudio/1.0 (iOS; LiveContainer)", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw FetchError.requestFailed(url, error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw FetchError.requestFailed(url, "invalid response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw FetchError.httpStatus(url, http.statusCode)
        }
        let page: TagPage
        do {
            page = try JSONDecoder().decode(TagPage.self, from: data)
        } catch {
            throw FetchError.decodeFailed(url, error.localizedDescription)
        }

        let tags = page.results.compactMap { entry -> LCLinuxImageTag? in
            guard isUsableTag(entry.name, distro: distro) else { return nil }
            if let images = entry.images, !images.isEmpty,
               !images.contains(where: { $0.architecture == "arm64" && $0.os == "linux" }) {
                return nil
            }
            let updated = entry.lastUpdated.flatMap { Self.parseDate($0) }
            return LCLinuxImageTag(
                name: entry.name,
                sizeMB: entry.fullSize.map { Int($0 / (1024 * 1024)) },
                updatedAt: updated
            )
        }
        let unique = Dictionary(tags.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first }).values
        return Array(unique).sorted(by: Self.sortTag)
    }

    /// Current release tags first (e.g. 26.10, 26.04, 24.04), then rolling/codename tags.
    private static func sortTag(_ a: LCLinuxImageTag, _ b: LCLinuxImageTag) -> Bool {
        let av = versionNumbers(a.name)
        let bv = versionNumbers(b.name)
        if let av, let bv {
            for (x, y) in zip(av, bv) where x != y { return x > y }
            return av.count > bv.count
        }
        if av != nil { return true }
        if bv != nil { return false }
        let ad = a.updatedAt ?? .distantPast
        let bd = b.updatedAt ?? .distantPast
        if ad != bd { return ad > bd }
        return a.name.localizedStandardCompare(b.name) == .orderedAscending
    }

    private static func versionNumbers(_ tag: String) -> [Int]? {
        let pattern = #"^(\d+(?:\.\d+)+|[4-9]\d)(?:-slim)?$"#
        guard let match = try? NSRegularExpression(pattern: pattern).firstMatch(
            in: tag, range: NSRange(tag.startIndex..., in: tag)
        ), let range = Range(match.range(at: 1), in: tag) else { return nil }
        return tag[range].split(separator: ".").compactMap { Int($0) }
    }

    private static func isUsableTag(_ name: String, distro: LCLinuxDistroID) -> Bool {
        guard !name.isEmpty,
              !name.localizedCaseInsensitiveContains("window"),
              !name.contains("-20"), // dated snapshot builds (e.g. noble-20261214)
              !name.hasSuffix("-arm64v8") else { return false }
        switch distro {
        case .ubuntu:
            // Only real release numbers, codenames, and the devel rolling tag.
            if versionNumbers(name) != nil { return true }
            return ["latest", "devel", "noble", "resolute", "stonking", "questing", "jammy", "focal", "natty", "tenacious"].contains(name)
        case .debian:
            return versionNumbers(name) != nil || ["latest", "stable", "testing", "unstable", "stable-slim", "bookworm", "bookworm-slim", "trixie", "trixie-slim", "forky", "forky-slim", "sid"].contains(name)
        case .fedora:
            return versionNumbers(name) != nil || ["latest", "rawhide"].contains(name)
        default:
            return true
        }
    }

    private static func parseDate(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
    }
}
