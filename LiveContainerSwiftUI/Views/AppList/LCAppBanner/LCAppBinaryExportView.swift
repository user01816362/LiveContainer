//
//  LCAppBinaryExportView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

struct LCAppBinaryExportView: View {
    let items: [AppBinaryExportItem]
    let onCancel: () -> Void
    let onExport: ([AppBinaryExportItem]) -> Void
    let onCopyToModules: ([AppBinaryExportItem]) -> Void

    @State private var selectedItemIDs: Set<String>
    @State private var inspectingItem: AppBinaryExportItem?
    @State private var searchText = ""

    init(
        items: [AppBinaryExportItem],
        onCancel: @escaping () -> Void,
        onExport: @escaping ([AppBinaryExportItem]) -> Void,
        onCopyToModules: @escaping ([AppBinaryExportItem]) -> Void
    ) {
        self.items = items
        self.onCancel = onCancel
        self.onExport = onExport
        self.onCopyToModules = onCopyToModules
        _selectedItemIDs = State(initialValue: Set(items.map(\.id)))
    }

    private var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool {
        !trimmedSearchText.isEmpty
    }

    private var filteredItems: [AppBinaryExportItem] {
        guard isSearching else { return items }
        return items.filter { item in
            item.relativePath.localizedCaseInsensitiveContains(trimmedSearchText)
                || item.url.lastPathComponent.localizedCaseInsensitiveContains(trimmedSearchText)
                || item.kind.rawValue.localizedCaseInsensitiveContains(trimmedSearchText)
        }
    }

    private var visibleIDs: Set<String> {
        Set(filteredItems.map(\.id))
    }

    private var areAllVisibleSelected: Bool {
        !visibleIDs.isEmpty && visibleIDs.isSubset(of: selectedItemIDs)
    }

    private var selectToggleTitle: String {
        if isSearching {
            return areAllVisibleSelected ? "Deselect Shown" : "Select Shown"
        }
        return areAllVisibleSelected ? "Deselect All" : "Select All"
    }

    private var selectedItems: [AppBinaryExportItem] {
        items.filter { selectedItemIDs.contains($0.id) }
    }

    private func toggleVisibleSelection() {
        if areAllVisibleSelected {
            selectedItemIDs.subtract(visibleIDs)
        } else {
            selectedItemIDs.formUnion(visibleIDs)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(filteredItems) { item in
                    HStack(spacing: 12) {
                        Button {
                            if selectedItemIDs.contains(item.id) {
                                selectedItemIDs.remove(item.id)
                            } else {
                                selectedItemIDs.insert(item.id)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: selectedItemIDs.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selectedItemIDs.contains(item.id) ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.relativePath)
                                        .font(.system(.body, design: .monospaced))
                                    Text(item.kind.rawValue)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            inspectingItem = item
                        } label: {
                            Image(systemName: "cpu")
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Inspect \(item.relativePath)")
                    }
                }
            }
            .overlay {
                if items.isEmpty {
                    ContentUnavailableView(
                        "No Frameworks or Dylibs",
                        systemImage: "shippingbox",
                        description: Text("No .dylib or .framework was found in this app bundle.")
                    )
                } else if filteredItems.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                }
            }
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Search frameworks & dylibs"
            )
            .navigationTitle("Export Dylibs & Frameworks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(selectedItems.isEmpty ? "Export" : "Export (\(selectedItems.count))") {
                        onExport(selectedItems)
                    }
                    .disabled(selectedItems.isEmpty)
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    if !items.isEmpty {
                        Button(selectToggleTitle, action: toggleVisibleSelection)
                            .disabled(filteredItems.isEmpty)
                    }
                    Spacer()
                    Button(selectedItems.isEmpty ? "Copy to Modules" : "Copy to Modules (\(selectedItems.count))") {
                        onCopyToModules(selectedItems)
                    }
                    .disabled(selectedItems.isEmpty)
                }
            }
            .sheet(item: $inspectingItem) { item in
                NavigationStack {
                    LCAppBinaryExportInspectorSheet(item: item) {
                        inspectingItem = nil
                    }
                }
            }
        }
    }
}

private struct LCAppBinaryExportInspectorSheet: View {
    let item: AppBinaryExportItem
    let onClose: () -> Void

    var body: some View {
        Group {
            if item.kind == .framework {
                LCBinaryInspectorView(bundleURL: item.url, title: item.url.lastPathComponent)
            } else {
                LCBinaryInspectorView(binaryURL: item.url, title: item.url.lastPathComponent)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Close", action: onClose)
            }
        }
    }
}
