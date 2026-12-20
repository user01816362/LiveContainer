//
//  LCPlistCollectionEditors.swift
//  LiveContainerSwiftUI
//

import SwiftUI

struct LCPlistEditableScalarKey: Identifiable {
    let key: String
    let value: LCPlistValue
    var id: String { key }
}

private struct LCPlistEditableArrayIndex: Identifiable {
    let index: Int
    let value: LCPlistValue
    var id: Int { index }
}

struct LCPlistKeyValueRowContent: View {
    let key: String
    let value: LCPlistValue

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(key)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.primary)
                    .lineLimit(2)
                Spacer(minLength: 6)
                Text(value.type.shortLabel)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(value.type.badgeColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(value.type.badgeColor.opacity(0.14), in: .capsule)
            }
            Text(value.summaryText)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Color.secondary)
                .lineLimit(3)
        }
        .padding(.vertical, 2)
    }
}

struct LCPlistDictionaryEditorView: View {
    let title: String
    let isReadOnly: Bool
    @Binding var dictionary: [String: LCPlistValue]

    @State private var searchQuery = ""
    @State private var showAddKeySheet = false
    @State private var editingScalar: LCPlistEditableScalarKey?

    private var sortedKeys: [String] {
        let keys = dictionary.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return keys }
        return keys.filter {
            $0.localizedCaseInsensitiveContains(q) ||
            (dictionary[$0]?.summaryText.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    var body: some View {
        List {
            if sortedKeys.isEmpty {
                Text(searchQuery.isEmpty ? "Empty dictionary." : "No matching entries.")
                    .foregroundStyle(Color.secondary)
            } else {
                ForEach(sortedKeys, id: \.self) { key in
                    if let value = dictionary[key] {
                        row(forKey: key, value: value)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchQuery, prompt: "Filter keys")
        .toolbar {
            if !isReadOnly {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showAddKeySheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
        }
        .sheet(isPresented: $showAddKeySheet) {
            LCPlistAddKeySheet(existingKeys: Set(dictionary.keys), showPresets: false) { newKey, newValue in
                dictionary[newKey] = newValue
            }
        }
        .sheet(item: $editingScalar) { item in
            LCPlistEntryEditorSheet(
                initialKey: item.key,
                initialValue: item.value,
                allowKeyRename: true,
                existingSiblingKeys: Set(dictionary.keys.filter { $0 != item.key })
            ) { updatedKey, updatedValue in
                if updatedKey != item.key {
                    dictionary.removeValue(forKey: item.key)
                }
                dictionary[updatedKey] = updatedValue
            }
        }
    }

    @ViewBuilder
    private func row(forKey key: String, value: LCPlistValue) -> some View {
        switch value {
        case .dictionary(let child):
            NavigationLink {
                LCPlistDictionaryEditorView(
                    title: key,
                    isReadOnly: isReadOnly,
                    dictionary: Binding(
                        get: {
                            if case .dictionary(let latest) = dictionary[key] { return latest }
                            return child
                        },
                        set: { dictionary[key] = .dictionary($0) }
                    )
                )
            } label: {
                LCPlistKeyValueRowContent(key: key, value: value)
            }
            .swipeActions(edge: .trailing) {
                if !isReadOnly {
                    Button(role: .destructive) {
                        dictionary.removeValue(forKey: key)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }

        case .array(let child):
            NavigationLink {
                LCPlistArrayEditorView(
                    title: key,
                    isReadOnly: isReadOnly,
                    array: Binding(
                        get: {
                            if case .array(let latest) = dictionary[key] { return latest }
                            return child
                        },
                        set: { dictionary[key] = .array($0) }
                    )
                )
            } label: {
                LCPlistKeyValueRowContent(key: key, value: value)
            }
            .swipeActions(edge: .trailing) {
                if !isReadOnly {
                    Button(role: .destructive) {
                        dictionary.removeValue(forKey: key)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }

        case .boolean(let flag):
            HStack(spacing: 10) {
                Button {
                    if !isReadOnly {
                        editingScalar = LCPlistEditableScalarKey(key: key, value: value)
                    }
                } label: {
                    LCPlistKeyValueRowContent(key: key, value: value)
                }
                .buttonStyle(.plain)

                Toggle("", isOn: Binding(
                    get: { flag },
                    set: { dictionary[key] = .boolean($0) }
                ))
                .labelsHidden()
                .disabled(isReadOnly)
            }
            .swipeActions(edge: .trailing) {
                if !isReadOnly {
                    Button(role: .destructive) {
                        dictionary.removeValue(forKey: key)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }

        default:
            Button {
                if !isReadOnly {
                    editingScalar = LCPlistEditableScalarKey(key: key, value: value)
                }
            } label: {
                LCPlistKeyValueRowContent(key: key, value: value)
            }
            .buttonStyle(.plain)
            .swipeActions(edge: .trailing) {
                if !isReadOnly {
                    Button(role: .destructive) {
                        dictionary.removeValue(forKey: key)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
    }
}

struct LCPlistArrayEditorView: View {
    let title: String
    let isReadOnly: Bool
    @Binding var array: [LCPlistValue]

    @State private var showAddItemSheet = false
    @State private var editingIndex: LCPlistEditableArrayIndex?

    var body: some View {
        List {
            if array.isEmpty {
                Text("Empty array.")
                    .foregroundStyle(Color.secondary)
            } else {
                ForEach(array.indices, id: \.self) { index in
                    row(at: index, value: array[index])
                }
                .onMove { source, destination in
                    guard !isReadOnly else { return }
                    array.move(fromOffsets: source, toOffset: destination)
                }
                .onDelete { offsets in
                    guard !isReadOnly else { return }
                    array.remove(atOffsets: offsets)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !isReadOnly {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    EditButton()
                    Button {
                        showAddItemSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
        }
        .sheet(isPresented: $showAddItemSheet) {
            LCPlistAddArrayItemSheet { newValue in
                array.append(newValue)
            }
        }
        .sheet(item: $editingIndex) { item in
            LCPlistEntryEditorSheet(
                initialKey: "[\(item.index)]",
                initialValue: item.value,
                allowKeyRename: false,
                existingSiblingKeys: []
            ) { _, updatedValue in
                if array.indices.contains(item.index) {
                    array[item.index] = updatedValue
                }
            }
        }
    }

    @ViewBuilder
    private func row(at index: Int, value: LCPlistValue) -> some View {
        let keyLabel = "[\(index)]"
        switch value {
        case .dictionary(let child):
            NavigationLink {
                LCPlistDictionaryEditorView(
                    title: keyLabel,
                    isReadOnly: isReadOnly,
                    dictionary: Binding(
                        get: {
                            if array.indices.contains(index), case .dictionary(let latest) = array[index] {
                                return latest
                            }
                            return child
                        },
                        set: { updated in
                            if array.indices.contains(index) {
                                array[index] = .dictionary(updated)
                            }
                        }
                    )
                )
            } label: {
                LCPlistKeyValueRowContent(key: keyLabel, value: value)
            }

        case .array(let child):
            NavigationLink {
                LCPlistArrayEditorView(
                    title: keyLabel,
                    isReadOnly: isReadOnly,
                    array: Binding(
                        get: {
                            if array.indices.contains(index), case .array(let latest) = array[index] {
                                return latest
                            }
                            return child
                        },
                        set: { updated in
                            if array.indices.contains(index) {
                                array[index] = .array(updated)
                            }
                        }
                    )
                )
            } label: {
                LCPlistKeyValueRowContent(key: keyLabel, value: value)
            }

        default:
            Button {
                if !isReadOnly {
                    editingIndex = LCPlistEditableArrayIndex(index: index, value: value)
                }
            } label: {
                LCPlistKeyValueRowContent(key: keyLabel, value: value)
            }
            .buttonStyle(.plain)
        }
    }
}
