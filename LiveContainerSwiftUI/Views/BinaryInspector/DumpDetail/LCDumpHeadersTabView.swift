//
//  LCDumpHeadersTabView.swift
//  LiveContainerSwiftUI
//
//  Virtualized Objective-C and Swift headers browser tab for LCDumpDetailView.
//

import SwiftUI

private enum LCDumpHeaderKindFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case objc = "ObjC"
    case swift = "Swift"

    var id: String { rawValue }
}

// MARK: - Tab 3: Virtualized Headers Browser

private struct LCDumpHeaderRowModel: Identifiable {
    let id: String
    let name: String
    let subtitle: String?
    let kindLabel: String
    let vmAddressText: String?
    let relativePath: String
    let isSwift: Bool
}

struct LCDumpHeadersTabView: View {
    let dumpId: String
    let targets: [LCDumpTargetManifest]
    @Binding var selectedTargetSlug: String
    let onOpenHeader: (String, String) -> Void

    private let store = LCDumpStore.shared

    @State private var allHeaderRows: [LCDumpHeaderRowModel] = []
    @State private var visibleHeaderRows: [LCDumpHeaderRowModel] = []
    @State private var kindFilter: LCDumpHeaderKindFilter = .all
    @State private var filterText = ""
    @State private var isLoading = false
    @State private var loadError: String?

    private var effectiveTargetSlug: String {
        if !selectedTargetSlug.isEmpty {
            return selectedTargetSlug
        }
        return targets.first?.slug ?? ""
    }

    var body: some View {
        VStack(spacing: 0) {
            LCDumpHeadersFilterBar(
                targets: targets,
                selectedTargetSlug: $selectedTargetSlug,
                kindFilter: $kindFilter,
                filterText: $filterText,
                totalCount: allHeaderRows.count,
                visibleCount: visibleHeaderRows.count
            )

            if effectiveTargetSlug.isEmpty {
                ContentUnavailableView(
                    "No Targets Available",
                    systemImage: "cpu",
                    description: Text("This dump does not contain any Mach-O targets.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isLoading && allHeaderRows.isEmpty {
                ProgressView("Loading header index…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loadError {
                ContentUnavailableView {
                    Label("Unable to List Headers", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(loadError)
                } actions: {
                    Button("Retry") {
                        Task { await loadHeaders() }
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.regular)
                    .buttonBorderShape(.capsule)
                    .fixedSize()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visibleHeaderRows.isEmpty {
                ContentUnavailableView(
                    allHeaderRows.isEmpty ? "No Generated Headers" : "No Matching Headers",
                    systemImage: "doc.plaintext",
                    description: Text(
                        allHeaderRows.isEmpty
                            ? "This target is encrypted or was dumped with a profile that skips header extraction."
                            : "Try clearing the filter or switching between All, ObjC, and Swift."
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(visibleHeaderRows) { row in
                        Button {
                            onOpenHeader(row.name, row.relativePath)
                        } label: {
                            LCDumpHeaderListRowView(
                                name: row.name,
                                subtitle: row.subtitle,
                                kindLabel: row.kindLabel,
                                vmAddressText: row.vmAddressText,
                                isSwift: row.isSwift
                            )
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .task(id: "\(dumpId)|\(effectiveTargetSlug)") {
            await loadHeaders()
        }
        .onChange(of: kindFilter) { _, _ in
            recomputeVisibleHeaders()
        }
        .onChange(of: filterText) { _, _ in
            recomputeVisibleHeaders()
        }
    }

    private func loadHeaders() async {
        let slug = effectiveTargetSlug
        guard !slug.isEmpty else {
            allHeaderRows = []
            visibleHeaderRows = []
            return
        }

        isLoading = true
        loadError = nil
        defer { isLoading = false }

        do {
            let items = try await store.listHeaders(dumpId: dumpId, targetSlug: slug)
            guard !Task.isCancelled else { return }
            allHeaderRows = items.map { item in
                let kindLabel = LCDumpDisplayHelpers.kindText(item.kind)
                let lowerKind = kindLabel.lowercased()
                let lowerPath = item.relativePath.lowercased()
                let isSwift = lowerKind.contains("swift") || lowerPath.hasSuffix(".swift")
                return LCDumpHeaderRowModel(
                    id: item.relativePath,
                    name: item.name,
                    subtitle: LCDumpDisplayHelpers.nonEmpty(item.subtitle),
                    kindLabel: kindLabel,
                    vmAddressText: LCDumpDisplayHelpers.formatAddress(item.vmAddress),
                    relativePath: item.relativePath,
                    isSwift: isSwift
                )
            }
            recomputeVisibleHeaders()
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
    }

    private func recomputeVisibleHeaders() {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        visibleHeaderRows = allHeaderRows.filter { row in
            switch kindFilter {
            case .all:
                break
            case .objc:
                if row.isSwift { return false }
            case .swift:
                if !row.isSwift { return false }
            }
            guard !q.isEmpty else { return true }
            return row.name.localizedCaseInsensitiveContains(q)
                || (row.subtitle?.localizedCaseInsensitiveContains(q) ?? false)
                || row.kindLabel.localizedCaseInsensitiveContains(q)
        }
    }
}

private struct LCDumpHeadersFilterBar: View {
    let targets: [LCDumpTargetManifest]
    @Binding var selectedTargetSlug: String
    @Binding var kindFilter: LCDumpHeaderKindFilter
    @Binding var filterText: String
    let totalCount: Int
    let visibleCount: Int

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if targets.count > 1 {
                    LCDumpTargetSelectorMenu(targets: targets, selectedTargetSlug: $selectedTargetSlug)
                }

                Picker("Header Kind", selection: $kindFilter) {
                    ForEach(LCDumpHeaderKindFilter.allCases) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
            }
            .padding(.horizontal, 14)

            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                TextField("Filter \(totalCount) headers…", text: $filterText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                if !filterText.isEmpty {
                    Button {
                        filterText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear header filter")
                }

                if totalCount > 0 {
                    Text("\(visibleCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 4)
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, !filterText.isEmpty ? 4 : 12)
            .frame(minHeight: 44)
            .glassEffect(.regular, in: .rect(cornerRadius: 12))
            .padding(.horizontal, 14)
            .padding(.bottom, 6)
        }
    }
}

private struct LCDumpHeaderListRowView: View {
    let name: String
    let subtitle: String?
    let kindLabel: String
    let vmAddressText: String?
    let isSwift: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(name)
                    .font(.subheadline.monospaced().weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                LCDumpBadgePill(kindLabel, tint: isSwift ? .pink : .orange)
            }

            if subtitle != nil || vmAddressText != nil {
                HStack(spacing: 8) {
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if let vmAddressText {
                        Text(vmAddressText)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}
