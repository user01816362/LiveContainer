//
//  LCDumpSummaryTabView.swift
//  LiveContainerSwiftUI
//
//  Summary tab for LCDumpDetailView: overview metadata, actions,
//  highlight entitlements, Mach-O targets, and SUMMARY.md preview.
//

import SwiftUI
import UIKit

// MARK: - Tab 1: Summary

struct LCDumpSummaryTabView: View {
    let dumpId: String
    let manifest: LCDumpManifest
    let summaryMarkdown: String
    let dumpDirectoryURL: URL
    @Binding var excludeCachesOnExport: Bool
    let isExportingZip: Bool
    let isRedumping: Bool
    let isDeleting: Bool
    let canCompare: Bool
    let onAskAgent: (() -> Void)?
    let onExportZip: () -> Void
    let onRedump: (LCDumpProfile) -> Void
    let onCompare: () -> Void
    let onRequestDelete: () -> Void
    let onOpenSummaryFile: () -> Void
    let onJumpToTargetHeaders: (String) -> Void
    let onJumpToTargetMetadata: (String) -> Void
    let onCopyFeedback: (String) -> Void

    var body: some View {
        List {
            LCDumpSummaryOverviewSection(
                displayName: manifest.displayName,
                bundleIdentifier: LCDumpDisplayHelpers.nonEmpty(manifest.bundleIdentifier),
                versionSummary: LCDumpDisplayHelpers.versionBadge(
                    version: LCDumpDisplayHelpers.nonEmpty(manifest.version),
                    build: LCDumpDisplayHelpers.nonEmpty(manifest.build)
                ),
                profileName: LCDumpDisplayHelpers.profileName(manifest.profile),
                createdAtText: LCDumpDisplayHelpers.formatDate(manifest.createdAt),
                storage: manifest.storage,
                targetCount: manifest.targetCount,
                encryptedTargets: LCDumpDisplayHelpers.countOf(manifest.encryptedTargets),
                compatibilityIssues: LCDumpDisplayHelpers.countOf(manifest.compatibilityIssues),
                compatibilityWarnings: LCDumpDisplayHelpers.countOf(manifest.compatibilityWarnings),
                totalObjCClasses: manifest.totalObjCClasses,
                totalObjCProtocols: manifest.totalObjCProtocols,
                totalObjCCategories: manifest.totalObjCCategories,
                totalSwiftTypes: manifest.totalSwiftTypes,
                totalSymbols: manifest.totalSymbols,
                totalStrings: manifest.totalStrings,
                onAskAgent: onAskAgent
            )

            LCDumpSummaryActionsSection(
                dumpTitle: manifest.displayName,
                dumpDirectoryURL: dumpDirectoryURL,
                prunableCacheBytes: Int64(clamping: manifest.storage.prunableCacheBytes),
                excludeCachesOnExport: $excludeCachesOnExport,
                isExportingZip: isExportingZip,
                isRedumping: isRedumping,
                isDeleting: isDeleting,
                canCompare: canCompare,
                onAskAgent: onAskAgent,
                onExportZip: onExportZip,
                onRedump: onRedump,
                onCompare: onCompare,
                onRequestDelete: onRequestDelete
            )

            let entitlements = LCDumpDisplayHelpers.stringsOf(manifest.highlightEntitlements)
            if !entitlements.isEmpty {
                LCDumpHighlightEntitlementsSection(
                    entitlements: entitlements,
                    onCopy: { ent in
                        UIPasteboard.general.string = ent
                        onCopyFeedback("Entitlement")
                    }
                )
            }

            if !manifest.targets.isEmpty {
                LCDumpTargetsSection(
                    targets: manifest.targets,
                    onOpenHeaders: onJumpToTargetHeaders,
                    onOpenMetadata: onJumpToTargetMetadata,
                    onCopyUUID: { uuid in
                        UIPasteboard.general.string = uuid
                        onCopyFeedback("UUID")
                    }
                )
            }

            LCDumpSummaryMarkdownSection(
                markdown: summaryMarkdown,
                onCopy: {
                    UIPasteboard.general.string = summaryMarkdown
                    onCopyFeedback("SUMMARY.md")
                },
                onOpenFullReader: onOpenSummaryFile
            )
        }
        .listStyle(.insetGrouped)
    }
}

private struct LCDumpSummaryOverviewSection: View {
    let displayName: String
    let bundleIdentifier: String?
    let versionSummary: String?
    let profileName: String
    let createdAtText: String
    let storage: LCDumpStorageStats
    let targetCount: Int
    let encryptedTargets: Int
    let compatibilityIssues: Int
    let compatibilityWarnings: Int
    let totalObjCClasses: Int
    let totalObjCProtocols: Int
    let totalObjCCategories: Int
    let totalSwiftTypes: Int
    let totalSymbols: Int
    let totalStrings: Int
    let onAskAgent: (() -> Void)?

    var body: some View {
        Section("Overview & Disk Usage") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(displayName)
                            .font(.headline)
                        if let bundleIdentifier {
                            Text(bundleIdentifier)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }

                    if let onAskAgent {
                        Spacer(minLength: 8)
                        Button("Ask Agent", systemImage: "sparkles", action: onAskAgent)
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .buttonBorderShape(.capsule)
                            .fixedSize()
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        if let versionSummary {
                            LCDumpBadgePill(versionSummary, tint: .blue)
                        }
                        LCDumpBadgePill(profileName, tint: .indigo)
                        LCDumpBadgePill(
                            targetCount == 1 ? "1 Target" : "\(targetCount) Targets",
                            tint: .teal
                        )
                        if encryptedTargets > 0 {
                            LCDumpBadgePill(
                                "\(encryptedTargets) Encrypted",
                                systemImage: "lock.fill",
                                tint: .orange
                            )
                        }
                        if compatibilityIssues > 0 {
                            LCDumpBadgePill(
                                compatibilityIssues == 1 ? "1 Issue" : "\(compatibilityIssues) Issues",
                                systemImage: "xmark.octagon.fill",
                                tint: .red
                            )
                        } else if compatibilityWarnings > 0 {
                            LCDumpBadgePill(
                                compatibilityWarnings == 1 ? "1 Warning" : "\(compatibilityWarnings) Warnings",
                                systemImage: "exclamationmark.triangle.fill",
                                tint: .orange
                            )
                        } else {
                            LCDumpBadgePill("Compatible", systemImage: "checkmark.seal.fill", tint: .green)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .padding(.vertical, 2)

            LabeledContent("Created", value: createdAtText)
            LabeledContent("Disk Footprint", value: LCDumpDisplayHelpers.formatBytes(storage.totalBytes))
            LabeledContent("Prunable Caches", value: LCDumpDisplayHelpers.formatBytes(storage.prunableCacheBytes))
            LabeledContent("Files Generated", value: "\(storage.fileCount)")
            LabeledContent("ObjC Runtime", value: "\(totalObjCClasses) cls · \(totalObjCProtocols) proto · \(totalObjCCategories) cat")
            LabeledContent("Swift Types", value: "\(totalSwiftTypes)")
            LabeledContent("Symbols / Strings", value: "\(LCDumpDisplayHelpers.formatCompactCount(totalSymbols)) sym · \(LCDumpDisplayHelpers.formatCompactCount(totalStrings)) str")
        }
    }
}

private struct LCDumpSummaryActionsSection: View {
    let dumpTitle: String
    let dumpDirectoryURL: URL
    let prunableCacheBytes: Int64
    @Binding var excludeCachesOnExport: Bool
    let isExportingZip: Bool
    let isRedumping: Bool
    let isDeleting: Bool
    let canCompare: Bool
    let onAskAgent: (() -> Void)?
    let onExportZip: () -> Void
    let onRedump: (LCDumpProfile) -> Void
    let onCompare: () -> Void
    let onRequestDelete: () -> Void

    var body: some View {
        Section("Actions") {
            if let onAskAgent {
                Button(action: onAskAgent) {
                    Label("Ask Agent to Analyze Dump", systemImage: "sparkles")
                }
            }

            Toggle(isOn: $excludeCachesOnExport) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Exclude Search & String Caches")
                    if prunableCacheBytes > 0 {
                        Text("Saves ~\(LCDumpDisplayHelpers.formatBytes(prunableCacheBytes)) in exported ZIP")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Button(action: onExportZip) {
                Label(
                    isExportingZip ? "Building ZIP Archive…" : "Export Dump ZIP",
                    systemImage: "doc.zipper"
                )
            }
            .disabled(isExportingZip)

            NavigationLink {
                LCFileExplorerView(
                    root: LCFileExplorerRoot(
                        title: dumpTitle,
                        rootURL: dumpDirectoryURL,
                        isReadOnly: false
                    )
                )
            } label: {
                Label("Browse Dump Files", systemImage: "folder.fill")
            }

            Menu {
                ForEach(LCDumpProfile.allCases) { profile in
                    Button {
                        onRedump(profile)
                    } label: {
                        Text("\(profile.displayName) — \(profile.subtitle)")
                    }
                }
            } label: {
                Label(
                    isRedumping ? "Re-dumping…" : "Re-dump Keeping Notes",
                    systemImage: "arrow.clockwise.circle"
                )
            }
            .disabled(isRedumping)

            Button(action: onCompare) {
                Label("Compare With Another Dump…", systemImage: "arrow.left.arrow.right")
            }
            .disabled(!canCompare)

            Button(role: .destructive, action: onRequestDelete) {
                Label(isDeleting ? "Deleting Dump…" : "Delete Dump", systemImage: "trash")
            }
            .disabled(isDeleting)
        }
    }
}

private struct LCDumpHighlightEntitlementsSection: View {
    let entitlements: [String]
    let onCopy: (String) -> Void

    var body: some View {
        Section("Highlight Entitlements (\(entitlements.count))") {
            ForEach(entitlements, id: \.self) { entitlement in
                Button {
                    onCopy(entitlement)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "key.fill")
                            .font(.caption)
                            .foregroundStyle(.purple)
                            .accessibilityHidden(true)
                        Text(entitlement)
                            .font(.caption.monospaced())
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        Image(systemName: "doc.on.doc")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityHint("Copies entitlement to clipboard")
            }
        }
    }
}

private struct LCDumpTargetsSection: View {
    let targets: [LCDumpTargetManifest]
    let onOpenHeaders: (String) -> Void
    let onOpenMetadata: (String) -> Void
    let onCopyUUID: (String) -> Void

    var body: some View {
        Section("Mach-O Targets (\(targets.count))") {
            ForEach(targets) { target in
                LCDumpTargetCardRow(
                    slug: target.slug,
                    displayName: target.displayName,
                    kindLabel: LCDumpDisplayHelpers.kindText(target.kind),
                    relativeBinaryPath: target.relativeBinaryPath,
                    architecture: LCDumpDisplayHelpers.nonEmpty(target.architecture),
                    availableSlices: target.availableSlices,
                    uuid: LCDumpDisplayHelpers.nonEmpty(target.uuid),
                    formattedSize: LCDumpDisplayHelpers.formatBytes(target.binarySizeBytes),
                    isEncrypted: target.isEncrypted,
                    minOS: LCDumpDisplayHelpers.nonEmpty(target.minOS),
                    sdk: LCDumpDisplayHelpers.nonEmpty(target.sdk),
                    counts: target.counts,
                    hasObjCHeaders: target.hasObjCHeaders,
                    hasSwiftFiles: target.hasSwiftFiles,
                    onOpenHeaders: { onOpenHeaders(target.slug) },
                    onOpenMetadata: { onOpenMetadata(target.slug) },
                    onCopyUUID: onCopyUUID
                )
            }
        }
    }
}

private struct LCDumpTargetCardRow: View {
    let slug: String
    let displayName: String
    let kindLabel: String
    let relativeBinaryPath: String
    let architecture: String?
    let availableSlices: [String]
    let uuid: String?
    let formattedSize: String
    let isEncrypted: Bool
    let minOS: String?
    let sdk: String?
    let counts: LCDumpTargetCounts
    let hasObjCHeaders: Bool
    let hasSwiftFiles: Bool
    let onOpenHeaders: () -> Void
    let onOpenMetadata: () -> Void
    let onCopyUUID: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(displayName)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 4)
                Text(formattedSize)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Text(relativeBinaryPath)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    LCDumpBadgePill(kindLabel, tint: .indigo)
                    if let architecture {
                        LCDumpBadgePill(architecture, tint: .blue)
                    }
                    if availableSlices.count > 1 {
                        LCDumpBadgePill(availableSlices.joined(separator: "+"), tint: .cyan)
                    }
                    if isEncrypted {
                        LCDumpBadgePill("Encrypted", systemImage: "lock.fill", tint: .orange)
                    }
                    if let minOS {
                        LCDumpBadgePill("Min iOS \(minOS)", tint: .secondary)
                    }
                    if let sdk {
                        LCDumpBadgePill("SDK \(sdk)", tint: .secondary)
                    }
                }
            }

            Text(countsLine)
                .font(.caption)
                .foregroundStyle(.secondary)

            if let uuid {
                Button {
                    onCopyUUID(uuid)
                } label: {
                    HStack(spacing: 4) {
                        Text("UUID:")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text(uuid)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Image(systemName: "doc.on.doc")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy UUID \(uuid)")
            }

            HStack(spacing: 8) {
                if hasObjCHeaders || hasSwiftFiles {
                    Button("Headers", systemImage: "chevron.left.forwardslash.chevron.right", action: onOpenHeaders)
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                }
                Button("Metadata", systemImage: "list.bullet.rectangle", action: onOpenMetadata)
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
            }
        }
        .padding(.vertical, 4)
    }

    private var countsLine: String {
        let totalSym = counts.functionStarts + counts.exports + counts.symtab
        return "\(counts.objcClasses) ObjC cls · \(counts.objcProtocols) proto · \(counts.objcCategories) cat · \(counts.swiftTypes) Swift · \(LCDumpDisplayHelpers.formatCompactCount(totalSym)) sym · \(LCDumpDisplayHelpers.formatCompactCount(counts.strings)) str"
    }
}

private struct LCDumpSummaryMarkdownSection: View {
    let markdown: String
    let onCopy: () -> Void
    let onOpenFullReader: () -> Void

    var body: some View {
        Section {
            if markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("SUMMARY.md is not available for this dump.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Button("Copy", systemImage: "doc.on.doc", action: onCopy)
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize()

                        Button("Full Reader", systemImage: "arrow.up.left.and.arrow.down.right", action: onOpenFullReader)
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize()
                    }

                    Text(markdown)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("SUMMARY.md")
        }
    }
}
