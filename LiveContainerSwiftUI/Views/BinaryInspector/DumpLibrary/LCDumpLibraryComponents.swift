//
//  LCDumpLibraryComponents.swift
//  LiveContainerSwiftUI
//
//  Shared dump UI support models, display formatters, badges, progress
//  banner, and child section views for LCDumpLibraryView.
//

import SwiftUI
import UIKit

// MARK: - Shared Dump UI Support Types

/// Navigation target used to push or present ``LCDumpDetailView`` without
/// requiring hashable conformance on manifest/index models.
struct LCDumpNavigationTarget: Identifiable, Hashable, Sendable {
    var id: String { dumpId }
    let dumpId: String
    let displayName: String
}

/// Wrapper for presenting a file URL via ``ActivityViewController``.
struct LCDumpShareItem: Identifiable, Sendable {
    var id: String { url.path }
    let url: URL
}

/// Pre-selected source descriptor passed to ``LCDumpCreateSheet`` (for example,
/// when dumping a specific app from ``LCAppBannerViewController``).
struct LCDumpSourceTarget: Identifiable, Hashable, Sendable {
    var id: String { sourceURL.path }
    let sourceURL: URL
    let displayName: String
    let bundleIdentifier: String?
    let version: String?
    let rootURL: URL?
    let needsSecurityScope: Bool
}

/// Pure formatting & representation helpers shared across Dump Library and Dump Detail views.
enum LCDumpDisplayHelpers {
    nonisolated static func formatBytes<T: BinaryInteger>(_ bytes: T) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    nonisolated static func formatCompactCount<T: BinaryInteger>(_ value: T) -> String {
        let count = Int64(clamping: value)
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        } else if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000.0)
        }
        return "\(count)"
    }

    nonisolated static func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        return nonEmpty(value)
    }

    nonisolated static func kindText(_ value: String) -> String {
        value
    }

    nonisolated static func kindText<T: RawRepresentable>(_ value: T) -> String where T.RawValue == String {
        value.rawValue
    }

    nonisolated static func scopeName(_ scope: LCDumpSearchScope) -> String {
        scope.displayName
    }

    nonisolated static func scopeName(_ scope: String) -> String {
        scope
    }

    nonisolated static func profileName(_ profile: LCDumpProfile) -> String {
        profile.displayName
    }

    nonisolated static func profileName(_ raw: String) -> String {
        raw
    }

    nonisolated static func asProfile(_ profile: LCDumpProfile) -> LCDumpProfile {
        profile
    }

    nonisolated static func asProfile(_ raw: String) -> LCDumpProfile {
        LCDumpProfile.allCases.first {
            $0.displayName.caseInsensitiveCompare(raw) == .orderedSame
        } ?? .standard
    }

    nonisolated static func formatAddress(_ address: UInt64) -> String? {
        address == 0 ? nil : String(format: "0x%llX", address)
    }

    nonisolated static func formatAddress(_ address: UInt64?) -> String? {
        guard let address else { return nil }
        return formatAddress(address)
    }

    nonisolated static func formatAddress(_ address: String) -> String? {
        nonEmpty(address)
    }

    nonisolated static func formatAddress(_ address: String?) -> String? {
        nonEmpty(address)
    }

    nonisolated static func formatDate(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    nonisolated static func formatDate(_ date: Date?) -> String {
        guard let date else { return "Unknown date" }
        return formatDate(date)
    }

    nonisolated static func formatDate(_ isoString: String) -> String {
        if let parsed = parseISO8601(isoString) {
            return formatDate(parsed)
        }
        return isoString
    }

    nonisolated static func formatDate(_ isoString: String?) -> String {
        guard let isoString, !isoString.isEmpty else { return "Unknown date" }
        return formatDate(isoString)
    }

    nonisolated static func sortTimestamp(_ date: Date) -> TimeInterval {
        date.timeIntervalSince1970
    }

    nonisolated static func sortTimestamp(_ date: Date?) -> TimeInterval {
        date?.timeIntervalSince1970 ?? 0
    }

    nonisolated static func sortTimestamp(_ isoString: String) -> TimeInterval {
        parseISO8601(isoString)?.timeIntervalSince1970 ?? 0
    }

    nonisolated static func sortTimestamp(_ isoString: String?) -> TimeInterval {
        guard let isoString else { return 0 }
        return sortTimestamp(isoString)
    }

    nonisolated static func countOf(_ value: Int) -> Int {
        value
    }

    nonisolated static func countOf<C: Collection>(_ value: C) -> Int {
        value.count
    }

    nonisolated static func stringsOf(_ value: Int) -> [String] {
        []
    }

    nonisolated static func stringsOf(_ value: [String]) -> [String] {
        value
    }

    nonisolated static func stringsOf(_ value: [String: String]) -> [String] {
        value.keys.sorted().map { "\($0): \(value[$0] ?? "")" }
    }

    nonisolated static func clampedFraction<T: BinaryFloatingPoint>(_ value: T) -> Double {
        min(max(Double(value), 0.0), 1.0)
    }

    nonisolated static func versionBadge(version: String?, build: String?) -> String? {
        let v = nonEmpty(version)
        let b = nonEmpty(build)
        switch (v, b) {
        case let (v?, b?) where v != b:
            return "v\(v) (\(b))"
        case let (v?, _):
            return "v\(v)"
        case let (nil, b?):
            return "Build \(b)"
        case (nil, nil):
            return nil
        }
    }

    private nonisolated static let iso8601FractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private nonisolated static let iso8601StandardStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    nonisolated private static func parseISO8601(_ value: String) -> Date? {
        if let parsed = try? iso8601FractionalStyle.parse(value) {
            return parsed
        }
        return try? iso8601StandardStyle.parse(value)
    }
}

/// Reusable semantic badge pill compatible with iOS 27 `@ContentBuilder` and Dynamic Type.
struct LCDumpBadgePill: View {
    let label: String
    let systemImage: String?
    let tint: Color

    @Environment(\.colorScheme) private var colorScheme

    init(_ label: String, systemImage: String? = nil, tint: Color) {
        self.label = label
        self.systemImage = systemImage
        self.tint = tint
    }

    private var foregroundColor: Color {
        if tint == .secondary {
            return colorScheme == .light ? Color.primary.opacity(0.76) : Color.secondary
        }
        return colorScheme == .light ? tint.mix(with: .black, by: 0.24) : tint.mix(with: .white, by: 0.12)
    }

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            Text(label)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .foregroundStyle(foregroundColor)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background {
            Capsule()
                .fill(tint.opacity(colorScheme == .light ? 0.13 : 0.20))
        }
        .overlay {
            Capsule()
                .strokeBorder(tint.opacity(colorScheme == .light ? 0.24 : 0.30), lineWidth: 0.5)
        }
    }
}

/// Reusable semantic grouped-surface active dump progress banner.
struct LCDumpProgressBanner: View {
    let progress: LCDumpProgress?
    var compact: Bool = false
    var onCancel: (() -> Void)? = nil

    var body: some View {
        let phaseText = progress.map { LCDumpDisplayHelpers.kindText($0.phase) } ?? "Preparing dump…"
        let currentTarget = progress.flatMap { LCDumpDisplayHelpers.nonEmpty($0.currentTargetName) }
        let completed = progress?.completedTargets ?? 0
        let total = progress?.totalTargets ?? 0
        let fraction = progress.map { LCDumpDisplayHelpers.clampedFraction($0.fraction) } ?? 0
        let radius: CGFloat = compact ? 14 : 16

        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(phaseText)
                    .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                    .lineLimit(2)
                Spacer(minLength: 8)
                if total > 0 {
                    Text("\(completed)/\(total)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                if let onCancel {
                    Button("Cancel", action: onCancel)
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .fixedSize()
                }
            }

            if let currentTarget {
                Text(currentTarget)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .tint(.accentColor)
        }
        .padding(compact ? 10 : 14)
        .background {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.45), lineWidth: 0.5)
        }
        .accessibilityElement(children: onCancel == nil ? .combine : .contain)
        .accessibilityLabel("Binary dump in progress: \(phaseText)")
        .accessibilityValue(total > 0 ? "\(completed) of \(total) targets, \(Int(fraction * 100)) percent" : "\(Int(fraction * 100)) percent")
    }
}

// MARK: - Library Child Section Views

struct LCDumpStoreErrorBanner: View {
    let message: String

    var body: some View {
        LCDumpStoreErrorRow(message: message)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.35), lineWidth: 0.5)
            }
    }
}

struct LCDumpStoreErrorRow: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Last Dump Warning")
                    .font(.subheadline.weight(.semibold))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

struct LCDumpLibrarySummarySection: View {
    let dumpCount: Int
    let totalBytes: Int64
    let prunableCacheBytes: Int64
    let totalObjCClasses: Int
    let totalSwiftTypes: Int
    let isPruning: Bool
    let onPruneCaches: () -> Void

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        LCDumpMetricTile(
                            title: "Dumps",
                            value: "\(dumpCount)",
                            systemImage: "archivebox.fill",
                            tint: .blue
                        )
                        LCDumpMetricTile(
                            title: "Disk Usage",
                            value: LCDumpDisplayHelpers.formatBytes(totalBytes),
                            systemImage: "internaldrive.fill",
                            tint: .indigo
                        )
                        LCDumpMetricTile(
                            title: "Prunable",
                            value: LCDumpDisplayHelpers.formatBytes(prunableCacheBytes),
                            systemImage: "sparkles",
                            tint: prunableCacheBytes > 0 ? .orange : .secondary
                        )
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("Saved Dumps", value: "\(dumpCount)")
                        LabeledContent("Disk Usage", value: LCDumpDisplayHelpers.formatBytes(totalBytes))
                        LabeledContent("Prunable Caches", value: LCDumpDisplayHelpers.formatBytes(prunableCacheBytes))
                    }
                    .font(.subheadline)
                }

                if dumpCount > 0 {
                    HStack(spacing: 8) {
                        Text("\(LCDumpDisplayHelpers.formatCompactCount(totalObjCClasses)) ObjC classes · \(LCDumpDisplayHelpers.formatCompactCount(totalSwiftTypes)) Swift types indexed")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        if prunableCacheBytes > 0 {
                            Button("Prune", action: onPruneCaches)
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .fixedSize()
                                .disabled(isPruning)
                                .accessibilityHint("Removes rebuildable search and raw string caches")
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }
}

private struct LCDumpMetricTile: View {
    let title: String
    let value: String
    let systemImage: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(tint.opacity(0.09))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(value)")
    }
}

struct LCDumpLibraryEmptyState: View {
    let isDumping: Bool
    let onCreateDump: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("No Organized Dumps", systemImage: "archivebox")
        } description: {
            Text("Create a searchable reverse-engineering dump of any installed app bundle, including ObjC/Swift headers, entitlements, symbols, and notes.")
        } actions: {
            Button("Create First Dump", systemImage: "plus", action: onCreateDump)
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .buttonBorderShape(.capsule)
                .fixedSize()
                .disabled(isDumping)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }
}

struct LCDumpGroupHeaderView: View {
    let title: String
    let bundleIdentifier: String?
    let dumpCount: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
                Text("\(dumpCount)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let bundleIdentifier {
                Text(bundleIdentifier)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textCase(nil)
            }
        }
        .textCase(nil)
    }
}

/// Unary list row representing one saved dump snapshot.
struct LCDumpLibraryRowView: View {
    let displayName: String
    let versionSummary: String?
    let architecture: String?
    let profileName: String
    let timestampText: String
    let formattedSize: String
    let targetCount: Int
    let objcCount: Int
    let swiftCount: Int
    let symbolCount: Int
    let encryptedTargets: Int
    let compatibilityIssues: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(displayName)
                        .font(.headline)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if let versionSummary {
                        Text(versionSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    Spacer(minLength: 4)
                    Text(formattedSize)
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(displayName)
                        .font(.headline)
                    HStack(spacing: 6) {
                        if let versionSummary {
                            Text(versionSummary)
                        }
                        Text(formattedSize)
                            .monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Text(countsSummaryText)
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if let architecture {
                        LCDumpBadgePill(architecture, tint: .blue)
                    }
                    LCDumpBadgePill(profileName, tint: .indigo)
                    if targetCount > 1 {
                        LCDumpBadgePill("\(targetCount) targets", tint: .teal)
                    }
                    if encryptedTargets > 0 {
                        LCDumpBadgePill(
                            encryptedTargets == 1 ? "1 Encrypted" : "\(encryptedTargets) Encrypted",
                            systemImage: "lock.fill",
                            tint: .orange
                        )
                    }
                    if compatibilityIssues > 0 {
                        LCDumpBadgePill(
                            compatibilityIssues == 1 ? "1 Issue" : "\(compatibilityIssues) Issues",
                            systemImage: "exclamationmark.triangle.fill",
                            tint: .red
                        )
                    }
                }
            }

            Text(timestampText)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
    }

    private var countsSummaryText: String {
        let objcText = "\(LCDumpDisplayHelpers.formatCompactCount(objcCount)) ObjC"
        let swiftText = "\(LCDumpDisplayHelpers.formatCompactCount(swiftCount)) Swift"
        if symbolCount > 0 {
            return "\(objcText) · \(swiftText) · \(LCDumpDisplayHelpers.formatCompactCount(symbolCount)) Symbols"
        }
        return "\(objcText) · \(swiftText)"
    }

    private var accessibilitySummary: String {
        var parts = [displayName]
        if let versionSummary { parts.append(versionSummary) }
        if let architecture { parts.append(architecture) }
        parts.append(countsSummaryText)
        parts.append(formattedSize)
        if encryptedTargets > 0 { parts.append("\(encryptedTargets) encrypted targets") }
        if compatibilityIssues > 0 { parts.append("\(compatibilityIssues) compatibility issues") }
        parts.append(timestampText)
        return parts.joined(separator: ", ")
    }
}
