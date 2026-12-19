//
//  LCBinaryXrefsSheetView.swift
//  LiveContainerSwiftUI
//
//  Modal cross-references (Xrefs) viewer for a target VM address inside the
//  Binary Inspector's ARM64 disassembler.
//

import SwiftUI
import UIKit

/// Sheet presenting ARM64 cross-references to a specific virtual address or symbol.
struct LCBinaryXrefsSheetView: View {
    let context: LCMachOParsedSliceContext
    let rootURL: URL?
    let needsSecurityScope: Bool
    let targetAddress: UInt64
    let targetLabel: String?
    let functionStarts: [LCMachOFunctionStart]
    let symbolMap: [UInt64: String]
    let onJumpToAddress: (UInt64) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var hits: [LCMachOXrefHit] = []
    @State private var filteredHits: [LCMachOXrefHit] = []
    @State private var searchQuery = ""
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var copiedSummary = false
    @State private var reloadToken = 0

    private var formattedTargetAddress: String {
        String(format: "0x%llX", targetAddress)
    }

    private var displayTargetTitle: String {
        if let targetLabel, !targetLabel.isEmpty {
            return targetLabel
        }
        return formattedTargetAddress
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if isLoading {
                    ProgressView("Scanning ARM64 cross-references…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    ContentUnavailableView {
                        Label("Xrefs Scan Failed", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button("Retry") {
                            reloadToken += 1
                        }
                        .buttonStyle(.glassProminent)
                    }
                } else if hits.isEmpty {
                    ContentUnavailableView(
                        "No Cross-References",
                        systemImage: "arrow.triangle.branch",
                        description: Text("No ARM64 references to \(displayTargetTitle) (\(formattedTargetAddress)) were found.")
                    )
                } else if filteredHits.isEmpty {
                    ContentUnavailableView.search(text: searchQuery)
                } else {
                    List {
                        Section {
                            ForEach(filteredHits) { hit in
                                LCBinaryXrefHitRow(
                                    hit: hit,
                                    onTap: {
                                        onJumpToAddress(hit.fromAddress)
                                        dismiss()
                                    },
                                    onJumpToCaller: { callerAddress in
                                        onJumpToAddress(callerAddress)
                                        dismiss()
                                    }
                                )
                            }
                        } header: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(displayTargetTitle)
                                    .font(.caption.monospaced().weight(.semibold))
                                    .textCase(nil)
                                Text("\(filteredHits.count) of \(hits.count) references to \(formattedTargetAddress)")
                                    .font(.caption2)
                                    .textCase(nil)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("Cross-References")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchQuery, prompt: "Filter callers, addresses, instructions")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if !hits.isEmpty {
                        Button {
                            copyAllHits()
                        } label: {
                            Label(
                                copiedSummary ? "Copied" : "Copy",
                                systemImage: copiedSummary ? "checkmark" : "doc.on.doc"
                            )
                        }
                    }
                }
            }
            .task(id: "\(targetAddress)#\(reloadToken)") {
                await scanXrefs()
            }
            .onChange(of: searchQuery) {
                recomputeFilteredHits()
            }
            .task(id: copiedSummary) {
                guard copiedSummary else { return }
                try? await Task.sleep(for: .seconds(1.4))
                copiedSummary = false
            }
        }
    }

    private func scanXrefs() async {
        isLoading = true
        errorMessage = nil

        let ctx = context
        let scopeRoot = rootURL ?? context.overview.fileURL
        let scope = needsSecurityScope
        let target = targetAddress
        let targetLabels: [UInt64: String] = targetLabel.map { [target: $0] } ?? [:]
        let starts = functionStarts
        let syms = symbolMap

        do {
            let scanned = try await lcRunOffMain {
                try LCMachOXrefScanner.scanXrefs(
                    context: ctx,
                    rootURL: scopeRoot,
                    needsSecurityScope: scope,
                    targetAddresses: [target],
                    targetLabels: targetLabels,
                    functionStarts: starts,
                    symbolMap: syms,
                    maxHits: 200
                )
            }
            if !Task.isCancelled {
                hits = scanned
                recomputeFilteredHits()
                isLoading = false
            }
        } catch {
            if !Task.isCancelled {
                hits = []
                filteredHits = []
                errorMessage = error.localizedDescription
                isLoading = false
            }
        }
    }

    private func recomputeFilteredHits() {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            filteredHits = hits
            return
        }
        filteredHits = hits.filter { hit in
            let fromHex = String(format: "0x%llX", hit.fromAddress)
            return fromHex.localizedCaseInsensitiveContains(q)
                || (hit.fromFunctionName?.localizedCaseInsensitiveContains(q) ?? false)
                || hit.kind.localizedCaseInsensitiveContains(q)
                || hit.instructionText.localizedCaseInsensitiveContains(q)
        }
    }

    private func copyAllHits() {
        var lines: [String] = ["; Cross-references to \(displayTargetTitle) (\(formattedTargetAddress))"]
        for hit in filteredHits {
            let caller = hit.fromFunctionName ?? hit.fromFunctionAddress.map { String(format: "sub_%llX", $0) } ?? "unknown"
            lines.append(String(format: "0x%llX [%@] (%@): %@", hit.fromAddress, hit.kind, caller, hit.instructionText))
        }
        UIPasteboard.general.string = lines.joined(separator: "\n")
        copiedSummary = true
    }
}

private struct LCBinaryXrefHitRow: View {
    let hit: LCMachOXrefHit
    let onTap: () -> Void
    let onJumpToCaller: (UInt64) -> Void

    private var fromHex: String {
        String(format: "0x%llX", hit.fromAddress)
    }

    private var callerDisplayName: String {
        if let name = hit.fromFunctionName, !name.isEmpty {
            return name
        }
        if let fnAddr = hit.fromFunctionAddress {
            return String(format: "sub_%llX", fnAddr)
        }
        return fromHex
    }

    private var kindTint: Color {
        let lower = hit.kind.lowercased()
        if lower.contains("call") || lower.contains("bl") {
            return .accentColor
        }
        if lower.contains("branch") || lower.contains("jump") {
            return .orange
        }
        if lower.contains("adrp") || lower.contains("data") || lower.contains("load") {
            return .teal
        }
        return .purple
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(hit.kind)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(kindTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(kindTint.opacity(0.14), in: .capsule)

                    Text(callerDisplayName)
                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Text(fromHex)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }

                Text(hit.instructionText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Jump to Reference", systemImage: "arrow.right.circle") {
                onTap()
            }
            if let fnAddr = hit.fromFunctionAddress, fnAddr != hit.fromAddress {
                Button("Jump to Caller Start", systemImage: "arrow.up.to.line") {
                    onJumpToCaller(fnAddr)
                }
            }
            Button("Copy Address", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = fromHex
            }
            Button("Copy Instruction", systemImage: "doc.on.doc.fill") {
                UIPasteboard.general.string = "\(fromHex): \(hit.instructionText)"
            }
        }
    }
}
