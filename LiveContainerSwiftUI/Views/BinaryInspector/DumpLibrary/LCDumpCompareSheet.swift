//
//  LCDumpCompareSheet.swift
//  LiveContainerSwiftUI
//
//  Modal sheet and full report viewer for comparing two saved binary
//  dumps via LCDumpStore.diffDumps.
//

import SwiftUI
import UIKit

// MARK: - Compare Two Dumps Sheet

/// Modal comparison tool calling ``LCDumpStore/diffDumps(oldDumpId:newDumpId:)``.
struct LCDumpDiffSheet: View {
    let entries: [LCDumpIndexEntry]
    let initialOldDumpId: String?
    let initialNewDumpId: String?

    private let store = LCDumpStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var oldDumpId: String = ""
    @State private var newDumpId: String = ""
    @State private var diffSummary: LCDumpDiffSummary?
    @State private var isDiffing = false
    @State private var diffError: String?
    @State private var shareItem: LCDumpShareItem?
    @State private var copiedReport = false
    @State private var showFullDiffReport = false

    private var isSameDumpSelected: Bool {
        !oldDumpId.isEmpty && oldDumpId == newDumpId
    }

    private var canCompare: Bool {
        !oldDumpId.isEmpty && !newDumpId.isEmpty && oldDumpId != newDumpId && !isDiffing
    }

    var body: some View {
        NavigationStack {
            List {
                LCDumpDiffSelectionSection(
                    entries: entries,
                    oldDumpId: $oldDumpId,
                    newDumpId: $newDumpId,
                    isSameDumpSelected: isSameDumpSelected,
                    isDiffing: isDiffing,
                    onSwap: {
                        let previousOld = oldDumpId
                        oldDumpId = newDumpId
                        newDumpId = previousOld
                        diffSummary = nil
                    }
                )

                if isDiffing {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Comparing ObjC classes, Swift types, entitlements, and linked libraries…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if let diffSummary {
                    LCDumpDiffResultSection(
                        diff: diffSummary,
                        copiedReport: copiedReport,
                        onCopyMarkdown: {
                            UIPasteboard.general.string = diffSummary.markdownReport
                            copiedReport = true
                        },
                        onShareMarkdown: {
                            Task { await shareDiffReport(diffSummary) }
                        },
                        onOpenFullReport: {
                            showFullDiffReport = true
                        }
                    )
                }
            }
            .listStyle(.insetGrouped)
            .safeAreaInset(edge: .bottom) {
                Button {
                    Task { await runDiff() }
                } label: {
                    Label(
                        isDiffing ? "Comparing…" : "Compare",
                        systemImage: "arrow.left.arrow.right"
                    )
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .buttonBorderShape(.capsule)
                .disabled(!canCompare)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background {
                    LinearGradient(
                        colors: [
                            Color(.systemGroupedBackground).opacity(0),
                            Color(.systemGroupedBackground).opacity(0.92)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .ignoresSafeArea(edges: .bottom)
                }
            }
            .navigationTitle("Compare Dumps")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $shareItem) { item in
                ActivityViewController(activityItems: [item.url])
                    .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showFullDiffReport) {
                if let diffSummary {
                    LCDumpFullDiffReportSheet(diff: diffSummary)
                }
            }
            .alert("Comparison Failed", item: $diffError) { _ in
                Button("lc.common.ok".loc, role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .task {
                configureInitialSelection()
            }
            .onChange(of: oldDumpId) { _, _ in
                if let current = diffSummary, current.oldDumpId != oldDumpId || current.newDumpId != newDumpId {
                    diffSummary = nil
                }
            }
            .onChange(of: newDumpId) { _, _ in
                if let current = diffSummary, current.oldDumpId != oldDumpId || current.newDumpId != newDumpId {
                    diffSummary = nil
                }
            }
            .task(id: copiedReport) {
                guard copiedReport else { return }
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                copiedReport = false
            }
        }
    }

    private func configureInitialSelection() {
        guard oldDumpId.isEmpty && newDumpId.isEmpty else { return }
        if let initialNewDumpId {
            newDumpId = initialNewDumpId
        } else if let first = entries.first {
            newDumpId = first.dumpId
        }

        if let initialOldDumpId {
            oldDumpId = initialOldDumpId
        } else if let second = entries.first(where: { $0.dumpId != newDumpId }) {
            oldDumpId = second.dumpId
        }

        if canCompare && (initialOldDumpId != nil || initialNewDumpId != nil) {
            Task { await runDiff() }
        }
    }

    private func runDiff() async {
        guard canCompare else { return }
        isDiffing = true
        defer { isDiffing = false }
        do {
            diffSummary = try await store.diffDumps(oldDumpId: oldDumpId, newDumpId: newDumpId)
        } catch {
            diffError = error.localizedDescription
        }
    }

    private func shareDiffReport(_ diff: LCDumpDiffSummary) async {
        let report = diff.markdownReport
        let fileName = "DumpDiff-\(diff.oldDumpId.prefix(8))-vs-\(diff.newDumpId.prefix(8)).md"
        do {
            let url = try await lcRunOffMain { () throws -> URL in
                let dest = try lcExportArtifactFileURL(fileName: fileName)
                try report.write(to: dest, atomically: true, encoding: .utf8)
                return dest
            }
            shareItem = LCDumpShareItem(url: url)
        } catch {
            diffError = error.localizedDescription
        }
    }
}

private struct LCDumpDiffSelectionSection: View {
    let entries: [LCDumpIndexEntry]
    @Binding var oldDumpId: String
    @Binding var newDumpId: String
    let isSameDumpSelected: Bool
    let isDiffing: Bool
    let onSwap: () -> Void

    var body: some View {
        Section("Select Snapshots") {
            Picker("Base (Older)", selection: $oldDumpId) {
                ForEach(entries) { entry in
                    Text(label(for: entry)).tag(entry.dumpId)
                }
            }

            Picker("Target (Newer)", selection: $newDumpId) {
                ForEach(entries) { entry in
                    Text(label(for: entry)).tag(entry.dumpId)
                }
            }

            if isSameDumpSelected {
                Label("Choose two different snapshots to compare.", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Spacer(minLength: 8)
                Button("Swap Order", systemImage: "arrow.up.arrow.down", action: onSwap)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(isDiffing || entries.count < 2)
            }
            .padding(.vertical, 2)
        }
    }

    private func label(for entry: LCDumpIndexEntry) -> String {
        let version = LCDumpDisplayHelpers.versionBadge(
            version: LCDumpDisplayHelpers.nonEmpty(entry.version),
            build: LCDumpDisplayHelpers.nonEmpty(entry.build)
        )
        let date = LCDumpDisplayHelpers.formatDate(entry.createdAt)
        if let version {
            return "\(entry.displayName) \(version) · \(date)"
        }
        return "\(entry.displayName) · \(date)"
    }
}

private struct LCDumpDiffResultSection: View {
    let diff: LCDumpDiffSummary
    let copiedReport: Bool
    let onCopyMarkdown: () -> Void
    let onShareMarkdown: () -> Void
    let onOpenFullReport: () -> Void

    private static let previewLineLimit = 60

    private var hasAnyStructuralChanges: Bool {
        !diff.addedObjCClasses.isEmpty
            || !diff.removedObjCClasses.isEmpty
            || !diff.addedSwiftTypes.isEmpty
            || !diff.removedSwiftTypes.isEmpty
            || !diff.addedEntitlements.isEmpty
            || !diff.removedEntitlements.isEmpty
            || !diff.addedDylibs.isEmpty
            || !diff.removedDylibs.isEmpty
    }

    private var reportPreview: (text: String, totalLines: Int, isTruncated: Bool) {
        let allLines = diff.markdownReport.split(separator: "\n", omittingEmptySubsequences: false)
        if allLines.count <= Self.previewLineLimit {
            return (diff.markdownReport, allLines.count, false)
        }
        let preview = allLines.prefix(Self.previewLineLimit).joined(separator: "\n")
        return (preview, allLines.count, true)
    }

    var body: some View {
        Section("Delta Summary") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    LCDumpBadgePill(
                        "ObjC +\(diff.addedObjCClasses.count) / -\(diff.removedObjCClasses.count)",
                        tint: .orange
                    )
                    LCDumpBadgePill(
                        "Swift +\(diff.addedSwiftTypes.count) / -\(diff.removedSwiftTypes.count)",
                        tint: .pink
                    )
                    LCDumpBadgePill(
                        "Entitlements +\(diff.addedEntitlements.count) / -\(diff.removedEntitlements.count)",
                        tint: .purple
                    )
                    LCDumpBadgePill(
                        "Dylibs +\(diff.addedDylibs.count) / -\(diff.removedDylibs.count)",
                        tint: .blue
                    )
                }
                .padding(.vertical, 2)
            }

            if !hasAnyStructuralChanges {
                Label("No structural changes detected between these snapshots.", systemImage: "checkmark.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                LCDumpDiffCategoryDisclosure(
                    title: "ObjC Classes",
                    added: diff.addedObjCClasses,
                    removed: diff.removedObjCClasses
                )
                LCDumpDiffCategoryDisclosure(
                    title: "Swift Types",
                    added: diff.addedSwiftTypes,
                    removed: diff.removedSwiftTypes
                )
                LCDumpDiffCategoryDisclosure(
                    title: "Entitlements",
                    added: diff.addedEntitlements,
                    removed: diff.removedEntitlements
                )
                LCDumpDiffCategoryDisclosure(
                    title: "Linked Dylibs",
                    added: diff.addedDylibs,
                    removed: diff.removedDylibs
                )
            }
        }

        let preview = reportPreview
        Section("Markdown Diff Report") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button {
                        onCopyMarkdown()
                    } label: {
                        Label(copiedReport ? "Copied" : "Copy Report", systemImage: copiedReport ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()

                    Button("Share .md", systemImage: "square.and.arrow.up", action: onShareMarkdown)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()

                    Button("Open Full Diff", systemImage: "arrow.up.left.and.arrow.down.right", action: onOpenFullReport)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                }
                .padding(.vertical, 2)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(preview.text)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if preview.isTruncated {
                    Text("Showing first \(Self.previewLineLimit) of \(preview.totalLines) lines. Tap \"Open Full Diff\" to view the complete report.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
            .environment(\.layoutDirection, .leftToRight)
        }
    }
}

private struct LCDumpFullDiffReportSheet: View {
    let diff: LCDumpDiffSummary

    @Environment(\.dismiss) private var dismiss
    @State private var wrapLines = true
    @State private var copied = false
    @State private var shareItem: LCDumpShareItem?
    @State private var shareError: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("\(diff.oldDumpId) → \(diff.newDumpId)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button {
                        wrapLines.toggle()
                    } label: {
                        Label(wrapLines ? "Wrapped" : "No Wrap", systemImage: wrapLines ? "text.justify.left" : "arrow.left.and.right.text.vertical")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)

                ScrollView(wrapLines ? [.vertical] : [.vertical, .horizontal]) {
                    Text(diff.markdownReport)
                        .font(.caption.monospaced())
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: !wrapLines, vertical: false)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .environment(\.layoutDirection, .leftToRight)
            }
            .navigationTitle("Full Diff Report")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        UIPasteboard.general.string = diff.markdownReport
                        copied = true
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    }
                    .accessibilityLabel(copied ? "Copied" : "Copy Diff Report")

                    Button {
                        Task { await exportMarkdownFile() }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Share Markdown Diff")
                }
            }
            .sheet(item: $shareItem) { item in
                ActivityViewController(activityItems: [item.url])
                    .presentationDetents([.medium, .large])
            }
            .alert("Share Failed", item: $shareError) { _ in
                Button("lc.common.ok".loc, role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                copied = false
            }
        }
    }

    private func exportMarkdownFile() async {
        let report = diff.markdownReport
        let fileName = "DumpDiff-\(diff.oldDumpId.prefix(8))-vs-\(diff.newDumpId.prefix(8)).md"
        do {
            let url = try await lcRunOffMain { () throws -> URL in
                let dest = try lcExportArtifactFileURL(fileName: fileName)
                try report.write(to: dest, atomically: true, encoding: .utf8)
                return dest
            }
            shareItem = LCDumpShareItem(url: url)
        } catch {
            shareError = error.localizedDescription
        }
    }
}

private struct LCDumpDiffCategoryDisclosure: View {
    let title: String
    let added: [String]
    let removed: [String]

    var body: some View {
        DisclosureGroup("\(title) (+\(added.count) / -\(removed.count))") {
            if added.isEmpty && removed.isEmpty {
                Text("No changes detected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(added.prefix(100)), id: \.self) { item in
                    HStack(spacing: 6) {
                        Text("+")
                            .font(.caption.monospaced().bold())
                            .foregroundStyle(.green)
                        Text(item)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                if added.count > 100 {
                    Text("…and \(added.count - 100) more added")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(removed.prefix(100)), id: \.self) { item in
                    HStack(spacing: 6) {
                        Text("-")
                            .font(.caption.monospaced().bold())
                            .foregroundStyle(.red)
                        Text(item)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                if removed.count > 100 {
                    Text("…and \(removed.count - 100) more removed")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
