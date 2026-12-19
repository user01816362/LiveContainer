//
//  LCBinaryHeadersSection.swift
//  LiveContainerSwiftUI
//
//  Headers tab for LiveContainer's Binary Inspector: Objective-C Classes,
//  Protocols, Categories, Class Hierarchy tree, Swift nominal types/fields,
//  and syntax-clean `.h` header detail viewer with single-file export.
//

import SwiftUI
import UIKit

private enum LCBinaryHeadersSubtab: String, CaseIterable, Identifiable {
    case classes = "Classes"
    case protocols = "Protocols"
    case categories = "Categories"
    case swift = "Swift"
    case hierarchy = "Hierarchy"

    var id: String { rawValue }
}

/// Renders the Objective-C & Swift Headers tab with live search and detail drill-down.
struct LCBinaryHeadersSection: View {
    let binaryName: String
    let isEncrypted: Bool
    let objcDump: LCObjCDumpResult?
    let swiftMetadata: LCSwiftMetadataResult?
    let isLoading: Bool
    let errorMessage: String?
    let onReload: () -> Void
    let onShareHeaderFile: (URL) -> Void
    var onJumpToDisassembly: ((UInt64) -> Void)? = nil

    @State private var subtab: LCBinaryHeadersSubtab = .classes
    @State private var searchQuery = ""

    var body: some View {
        VStack(spacing: 0) {
            if isEncrypted {
                ContentUnavailableView(
                    "Encrypted Binary",
                    systemImage: "lock.shield.fill",
                    description: Text(LCMachOInspectorError.encryptedBinaryCannotDump.localizedDescription)
                )
            } else if isLoading && objcDump == nil && swiftMetadata == nil {
                ProgressView("Decoding ObjC & Swift runtime metadata…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage {
                ContentUnavailableView {
                    Label("Header Dump Failed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("Retry", action: onReload)
                        .buttonStyle(.glassProminent)
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(LCBinaryHeadersSubtab.allCases) { tab in
                            Button {
                                subtab = tab
                            } label: {
                                Text(badgeTitle(for: tab))
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.glass)
                            .tint(subtab == tab ? .accentColor : .secondary)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                }

                switch subtab {
                case .classes:
                    LCObjCClassesListView(
                        classes: filteredClasses,
                        allClasses: objcDump?.classes ?? [],
                        allProtocols: objcDump?.protocols ?? [],
                        onShareHeaderFile: onShareHeaderFile,
                        onJumpToDisassembly: onJumpToDisassembly
                    )
                case .protocols:
                    LCObjCProtocolsListView(
                        protocols: filteredProtocols,
                        allClasses: objcDump?.classes ?? [],
                        allProtocols: objcDump?.protocols ?? [],
                        onShareHeaderFile: onShareHeaderFile,
                        onJumpToDisassembly: onJumpToDisassembly
                    )
                case .categories:
                    LCObjCCategoriesListView(
                        categories: filteredCategories,
                        allClasses: objcDump?.classes ?? [],
                        allProtocols: objcDump?.protocols ?? [],
                        onShareHeaderFile: onShareHeaderFile,
                        onJumpToDisassembly: onJumpToDisassembly
                    )
                case .swift:
                    LCSwiftTypesListView(
                        types: filteredSwiftTypes,
                        conformances: filteredSwiftConformances,
                        associatedTypes: filteredSwiftAssociatedTypes,
                        allConformances: swiftMetadata?.conformances ?? [],
                        allAssociatedTypes: swiftMetadata?.associatedTypes ?? [],
                        searchQuery: searchQuery
                    )
                case .hierarchy:
                    LCObjCHierarchyListView(
                        classes: objcDump?.classes ?? [],
                        allProtocols: objcDump?.protocols ?? [],
                        searchQuery: searchQuery,
                        onShareHeaderFile: onShareHeaderFile,
                        onJumpToDisassembly: onJumpToDisassembly
                    )
                }
            }
        }
        .searchable(text: $searchQuery, prompt: "Search classes, methods, Swift types & conformances")
    }

    private func badgeTitle(for tab: LCBinaryHeadersSubtab) -> String {
        switch tab {
        case .classes: return "Classes (\(objcDump?.classes.count ?? 0))"
        case .protocols: return "Protocols (\(objcDump?.protocols.count ?? 0))"
        case .categories: return "Categories (\(objcDump?.categories.count ?? 0))"
        case .swift:
            let typeCount = swiftMetadata?.types.count ?? 0
            let totalSwift = typeCount + (swiftMetadata?.conformances.count ?? 0) + (swiftMetadata?.associatedTypes.count ?? 0)
            return "Swift (\(typeCount > 0 ? typeCount : totalSwift))"
        case .hierarchy: return "Hierarchy"
        }
    }

    private var filteredClasses: [LCObjCClassInfo] {
        let items = objcDump?.classes ?? []
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return items }
        return items.filter { cls in
            cls.name.localizedCaseInsensitiveContains(q)
                || (cls.superclassName?.localizedCaseInsensitiveContains(q) ?? false)
                || cls.instanceMethods.contains { $0.name.localizedCaseInsensitiveContains(q) }
                || cls.classMethods.contains { $0.name.localizedCaseInsensitiveContains(q) }
                || cls.properties.contains { $0.name.localizedCaseInsensitiveContains(q) }
        }
    }

    private var filteredProtocols: [LCObjCProtocolInfo] {
        let items = objcDump?.protocols ?? []
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return items }
        return items.filter { proto in
            proto.name.localizedCaseInsensitiveContains(q)
                || proto.requiredInstanceMethods.contains { $0.name.localizedCaseInsensitiveContains(q) }
                || proto.optionalInstanceMethods.contains { $0.name.localizedCaseInsensitiveContains(q) }
        }
    }

    private var filteredCategories: [LCObjCCategoryInfo] {
        let items = objcDump?.categories ?? []
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return items }
        return items.filter { cat in
            cat.name.localizedCaseInsensitiveContains(q)
                || cat.className.localizedCaseInsensitiveContains(q)
                || cat.instanceMethods.contains { $0.name.localizedCaseInsensitiveContains(q) }
        }
    }

    private var filteredSwiftTypes: [LCSwiftTypeInfo] {
        let items = swiftMetadata?.types ?? []
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return items }
        return items.filter { type in
            type.name.localizedCaseInsensitiveContains(q)
                || type.fields.contains { $0.name.localizedCaseInsensitiveContains(q) }
        }
    }

    private var filteredSwiftConformances: [LCSwiftConformanceInfo] {
        let items = swiftMetadata?.conformances ?? []
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return items }
        return items.filter { conf in
            conf.typeName.localizedCaseInsensitiveContains(q)
                || conf.protocolName.localizedCaseInsensitiveContains(q)
        }
    }

    private var filteredSwiftAssociatedTypes: [LCSwiftAssociatedTypeInfo] {
        let items = swiftMetadata?.associatedTypes ?? []
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return items }
        return items.filter { assoc in
            assoc.conformingTypeName.localizedCaseInsensitiveContains(q)
                || assoc.protocolName.localizedCaseInsensitiveContains(q)
                || assoc.mappings.contains { key, value in
                    key.localizedCaseInsensitiveContains(q)
                        || value.localizedCaseInsensitiveContains(q)
                }
        }
    }
}

// MARK: - Nominal Subviews for ObjC & Swift Lists

private struct LCObjCClassesListView: View {
    let classes: [LCObjCClassInfo]
    let allClasses: [LCObjCClassInfo]
    let allProtocols: [LCObjCProtocolInfo]
    let onShareHeaderFile: (URL) -> Void
    let onJumpToDisassembly: ((UInt64) -> Void)?

    var body: some View {
        if classes.isEmpty {
            ContentUnavailableView(
                "No Objective-C Classes",
                systemImage: "doc.text",
                description: Text("No Objective-C classes matched in this slice.")
            )
        } else {
            List(classes) { cls in
                NavigationLink {
                    LCObjCHeaderDetailView(
                        title: "\(cls.name).h",
                        target: .objcClass(cls),
                        superclassName: cls.superclassName,
                        protocols: cls.protocols,
                        memberSummary: "\(cls.properties.count) props · \(cls.instanceMethods.count + cls.classMethods.count) methods · \(cls.ivars.count) ivars",
                        allClasses: allClasses,
                        allProtocols: allProtocols,
                        onShareHeaderFile: onShareHeaderFile,
                        onJumpToDisassembly: onJumpToDisassembly
                    )
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(cls.name)
                                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                                .lineLimit(1)
                            if cls.isSwiftClass {
                                Text("Swift")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.pink)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(.pink.opacity(0.14), in: .capsule)
                            }
                        }
                        HStack(spacing: 8) {
                            if let sup = cls.superclassName {
                                Text(": \(sup)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Text("\(cls.instanceMethods.count + cls.classMethods.count)m · \(cls.properties.count)p")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .listStyle(.insetGrouped)
        }
    }
}

private struct LCObjCProtocolsListView: View {
    let protocols: [LCObjCProtocolInfo]
    let allClasses: [LCObjCClassInfo]
    let allProtocols: [LCObjCProtocolInfo]
    let onShareHeaderFile: (URL) -> Void
    let onJumpToDisassembly: ((UInt64) -> Void)?

    var body: some View {
        if protocols.isEmpty {
            ContentUnavailableView("No Protocols", systemImage: "doc.text", description: Text("No Objective-C protocols found."))
        } else {
            List(protocols) { proto in
                NavigationLink {
                    let count = proto.requiredInstanceMethods.count + proto.requiredClassMethods.count
                        + proto.optionalInstanceMethods.count + proto.optionalClassMethods.count
                    LCObjCHeaderDetailView(
                        title: "\(proto.name)-Protocol.h",
                        target: .objcProtocol(proto),
                        superclassName: nil,
                        protocols: proto.adoptedProtocols,
                        memberSummary: "\(proto.properties.count) props · \(count) methods",
                        allClasses: allClasses,
                        allProtocols: allProtocols,
                        onShareHeaderFile: onShareHeaderFile,
                        onJumpToDisassembly: onJumpToDisassembly
                    )
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(proto.name)
                            .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                        Text("\(proto.requiredInstanceMethods.count + proto.optionalInstanceMethods.count) methods · \(proto.properties.count) props")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            }
            .listStyle(.insetGrouped)
        }
    }
}

private struct LCObjCCategoriesListView: View {
    let categories: [LCObjCCategoryInfo]
    let allClasses: [LCObjCClassInfo]
    let allProtocols: [LCObjCProtocolInfo]
    let onShareHeaderFile: (URL) -> Void
    let onJumpToDisassembly: ((UInt64) -> Void)?

    var body: some View {
        if categories.isEmpty {
            ContentUnavailableView("No Categories", systemImage: "doc.text", description: Text("No Objective-C categories found."))
        } else {
            List(categories) { cat in
                NavigationLink {
                    LCObjCHeaderDetailView(
                        title: "\(cat.className)+\(cat.name).h",
                        target: .objcCategory(cat),
                        superclassName: nil,
                        protocols: cat.protocols,
                        memberSummary: "\(cat.properties.count) props · \(cat.instanceMethods.count + cat.classMethods.count) methods",
                        allClasses: allClasses,
                        allProtocols: allProtocols,
                        onShareHeaderFile: onShareHeaderFile,
                        onJumpToDisassembly: onJumpToDisassembly
                    )
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(cat.className) (\(cat.name))")
                            .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                        Text("\(cat.instanceMethods.count + cat.classMethods.count) methods · \(cat.properties.count) props")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            }
            .listStyle(.insetGrouped)
        }
    }
}

private enum LCSwiftMetadataScope: String, CaseIterable, Identifiable {
    case all = "All"
    case types = "Types"
    case conformances = "Conformances"
    case associatedTypes = "Assoc Types"

    var id: String { rawValue }
}

private struct LCSwiftTypesListView: View {
    let types: [LCSwiftTypeInfo]
    let conformances: [LCSwiftConformanceInfo]
    let associatedTypes: [LCSwiftAssociatedTypeInfo]
    let allConformances: [LCSwiftConformanceInfo]
    let allAssociatedTypes: [LCSwiftAssociatedTypeInfo]
    let searchQuery: String

    @State private var scope: LCSwiftMetadataScope = .all

    private var hasAnyFilteredContent: Bool {
        switch scope {
        case .all:
            return !types.isEmpty || !conformances.isEmpty || !associatedTypes.isEmpty
        case .types:
            return !types.isEmpty
        case .conformances:
            return !conformances.isEmpty
        case .associatedTypes:
            return !associatedTypes.isEmpty
        }
    }

    private var shownTypes: [LCSwiftTypeInfo] {
        guard scope == .all || scope == .types else { return [] }
        let cap = scope == .all ? 400 : 2000
        return types.count > cap ? Array(types.prefix(cap)) : types
    }

    private var shownConformances: [LCSwiftConformanceInfo] {
        guard scope == .all || scope == .conformances else { return [] }
        let cap = scope == .all ? 250 : 2000
        return conformances.count > cap ? Array(conformances.prefix(cap)) : conformances
    }

    private var shownAssociatedTypes: [LCSwiftAssociatedTypeInfo] {
        guard scope == .all || scope == .associatedTypes else { return [] }
        let cap = scope == .all ? 250 : 2000
        return associatedTypes.count > cap ? Array(associatedTypes.prefix(cap)) : associatedTypes
    }

    var body: some View {
        VStack(spacing: 0) {
            if !allConformances.isEmpty || !allAssociatedTypes.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(LCSwiftMetadataScope.allCases) { item in
                            Button(scopeLabel(for: item)) {
                                scope = item
                            }
                            .buttonStyle(.glass)
                            .controlSize(.mini)
                            .tint(scope == item ? .accentColor : .secondary)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
                }
            }

            if !hasAnyFilteredContent {
                if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView.search(text: searchQuery)
                } else {
                    ContentUnavailableView(
                        "No Swift Metadata",
                        systemImage: "swift",
                        description: Text("No __swift5_types, __swift5_protos, __swift5_proto, or __swift5_assocty descriptors found in this binary.")
                    )
                }
            } else {
                List {
                    let visibleTypes = shownTypes
                    if !visibleTypes.isEmpty {
                        Section("Types (\(visibleTypes.count == types.count ? "\(types.count)" : "\(visibleTypes.count) of \(types.count)"))") {
                            ForEach(visibleTypes) { type in
                                NavigationLink {
                                    LCSwiftTypeDetailView(
                                        type: type,
                                        conformances: matchingConformances(for: type.name),
                                        associatedTypes: matchingAssociatedTypes(for: type.name)
                                    )
                                } label: {
                                    HStack(spacing: 8) {
                                        Text(type.kind.rawValue)
                                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                                            .foregroundStyle(kindColor(type.kind))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(kindColor(type.kind).opacity(0.14), in: .capsule)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(type.name)
                                                .font(.system(.subheadline, design: .monospaced))
                                                .lineLimit(1)
                                            if !type.fields.isEmpty {
                                                Text("\(type.fields.count) \(type.kind == .enumType ? "cases" : "fields")")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }

                    let visibleConformances = shownConformances
                    if !visibleConformances.isEmpty {
                        Section("Protocol Conformances (\(visibleConformances.count == conformances.count ? "\(conformances.count)" : "\(visibleConformances.count) of \(conformances.count)"))") {
                            ForEach(visibleConformances) { conf in
                                LCSwiftConformanceRow(conformance: conf)
                            }
                        }
                    }

                    let visibleAssoc = shownAssociatedTypes
                    if !visibleAssoc.isEmpty {
                        Section("Associated Types (\(visibleAssoc.count == associatedTypes.count ? "\(associatedTypes.count)" : "\(visibleAssoc.count) of \(associatedTypes.count)"))") {
                            ForEach(visibleAssoc) { assoc in
                                LCSwiftAssociatedTypeRow(associatedType: assoc)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
    }

    private func scopeLabel(for item: LCSwiftMetadataScope) -> String {
        switch item {
        case .all: return "All"
        case .types: return "Types (\(types.count))"
        case .conformances: return "Conformances (\(conformances.count))"
        case .associatedTypes: return "Assoc Types (\(associatedTypes.count))"
        }
    }

    private func matchingConformances(for typeName: String) -> [LCSwiftConformanceInfo] {
        allConformances.filter { conf in
            conf.typeName == typeName || typeName.hasSuffix(".\(conf.typeName)") || conf.typeName.hasSuffix(".\(typeName)")
        }
    }

    private func matchingAssociatedTypes(for typeName: String) -> [LCSwiftAssociatedTypeInfo] {
        allAssociatedTypes.filter { assoc in
            assoc.conformingTypeName == typeName
                || typeName.hasSuffix(".\(assoc.conformingTypeName)")
                || assoc.conformingTypeName.hasSuffix(".\(typeName)")
        }
    }

    private func kindColor(_ kind: LCSwiftTypeKind) -> Color {
        switch kind {
        case .structType: return .blue
        case .classType: return .purple
        case .enumType: return .orange
        case .protocolType: return .teal
        }
    }
}

private struct LCSwiftConformanceRow: View {
    let conformance: LCSwiftConformanceInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(conformance.typeName)
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .lineLimit(1)
                Text(":")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Text(conformance.protocolName)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.teal)
                    .lineLimit(1)
            }
            Text(String(format: "0x%llX", conformance.vmAddress))
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Copy Conformance", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = "extension \(conformance.typeName): \(conformance.protocolName) {}"
            }
        }
    }
}

private struct LCSwiftAssociatedTypeRow: View {
    let associatedType: LCSwiftAssociatedTypeInfo

    private var sortedMappings: [(key: String, value: String)] {
        associatedType.mappings
            .map { (key: $0.key, value: $0.value) }
            .sorted { $0.key < $1.key }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text(associatedType.conformingTypeName)
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .lineLimit(1)
                Text(":")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Text(associatedType.protocolName)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.purple)
                    .lineLimit(1)
            }

            ForEach(sortedMappings, id: \.key) { pair in
                Text("typealias \(pair.key) = \(pair.value)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Copy Associated Types", systemImage: "doc.on.doc") {
                let body = sortedMappings
                    .map { "    typealias \($0.key) = \($0.value)" }
                    .joined(separator: "\n")
                UIPasteboard.general.string = "extension \(associatedType.conformingTypeName): \(associatedType.protocolName) {\n\(body)\n}"
            }
        }
    }
}

private struct LCObjCHierarchyRow: Identifiable {
    let id: String
    let cls: LCObjCClassInfo
    let depth: Int
}

private struct LCObjCHierarchyListView: View {
    let classes: [LCObjCClassInfo]
    let allProtocols: [LCObjCProtocolInfo]
    let searchQuery: String
    let onShareHeaderFile: (URL) -> Void
    let onJumpToDisassembly: ((UInt64) -> Void)?

    private var flattenedRows: [LCObjCHierarchyRow] {
        let byName = Dictionary(classes.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var childrenMap: [String: [LCObjCClassInfo]] = [:]
        var roots: [LCObjCClassInfo] = []

        for cls in classes {
            if let sup = cls.superclassName, byName[sup] != nil {
                childrenMap[sup, default: []].append(cls)
            } else {
                roots.append(cls)
            }
        }

        var rows: [LCObjCHierarchyRow] = []
        var visited = Set<String>()

        func appendSubtree(_ cls: LCObjCClassInfo, depth: Int) {
            guard depth <= 12, visited.insert(cls.name).inserted else { return }
            rows.append(LCObjCHierarchyRow(id: "\(cls.id)#\(depth)", cls: cls, depth: depth))
            for child in (childrenMap[cls.name] ?? []).sorted(by: { $0.name < $1.name }) {
                appendSubtree(child, depth: depth + 1)
            }
        }

        for root in roots.sorted(by: { $0.name < $1.name }) {
            appendSubtree(root, depth: 0)
        }

        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return rows }
        return rows.filter { $0.cls.name.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        let rows = flattenedRows
        if rows.isEmpty {
            ContentUnavailableView("No Class Hierarchy", systemImage: "list.bullet.indent", description: Text("No Objective-C classes available."))
        } else {
            List(rows) { row in
                NavigationLink {
                    LCObjCHeaderDetailView(
                        title: "\(row.cls.name).h",
                        target: .objcClass(row.cls),
                        superclassName: row.cls.superclassName,
                        protocols: row.cls.protocols,
                        memberSummary: "\(row.cls.properties.count) props · \(row.cls.instanceMethods.count + row.cls.classMethods.count) methods",
                        allClasses: classes,
                        allProtocols: allProtocols,
                        onShareHeaderFile: onShareHeaderFile,
                        onJumpToDisassembly: onJumpToDisassembly
                    )
                } label: {
                    HStack(spacing: 6) {
                        if row.depth > 0 {
                            Text(String(repeating: "  ", count: row.depth) + "└")
                                .font(.caption.monospaced())
                                .foregroundStyle(.tertiary)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.cls.name)
                                .font(.system(.caption, design: .monospaced).weight(.semibold))
                                .lineLimit(1)
                            if row.depth == 0, let sup = row.cls.superclassName {
                                Text("inherits \(sup)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
        }
    }
}

private enum LCObjCHeaderTarget: Sendable {
    case objcClass(LCObjCClassInfo)
    case objcProtocol(LCObjCProtocolInfo)
    case objcCategory(LCObjCCategoryInfo)

    nonisolated func render() -> String {
        switch self {
        case let .objcClass(cls):
            return LCMachOObjCDumper.renderHeader(for: cls)
        case let .objcProtocol(proto):
            return LCMachOObjCDumper.renderHeader(for: proto)
        case let .objcCategory(cat):
            return LCMachOObjCDumper.renderHeader(for: cat)
        }
    }
}

/// Objective-C `.h` header viewer with lazy rendering, copy, single-file export,
/// superclass/protocol cross-navigation, and per-method IMP disassembly jump.
private struct LCObjCHeaderDetailView: View {
    let title: String
    let target: LCObjCHeaderTarget
    let superclassName: String?
    let protocols: [String]
    let memberSummary: String
    let allClasses: [LCObjCClassInfo]
    let allProtocols: [LCObjCProtocolInfo]
    let onShareHeaderFile: (URL) -> Void
    var onJumpToDisassembly: ((UInt64) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    @State private var headerCode = ""
    @State private var isRendering = true
    @State private var copied = false
    @State private var exportError: String?
    @State private var showMethodsSheet = false

    private var superclassMatch: LCObjCClassInfo? {
        guard let superclassName else { return nil }
        return allClasses.first { $0.name == superclassName }
    }

    private var disassembleableMethods: [LCObjCMethodInfo] {
        switch target {
        case let .objcClass(cls):
            return (cls.classMethods + cls.instanceMethods).filter { $0.implementationAddress != 0 }
        case let .objcCategory(cat):
            return (cat.classMethods + cat.instanceMethods).filter { $0.implementationAddress != 0 }
        case .objcProtocol:
            return []
        }
    }

    private func jumpToMethodIMP(_ address: UInt64) {
        guard let onJumpToDisassembly else { return }
        onJumpToDisassembly(address)
        dismiss()
    }

    var body: some View {
        let methods = disassembleableMethods
        let canDisassemble = onJumpToDisassembly != nil && !methods.isEmpty

        VStack(spacing: 0) {
            if superclassMatch != nil || !protocols.isEmpty || canDisassemble {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if canDisassemble {
                            Menu {
                                ForEach(methods.prefix(25)) { method in
                                    Button {
                                        jumpToMethodIMP(method.implementationAddress)
                                    } label: {
                                        Text("\(method.isClassMethod ? "+" : "-")\(method.name)  (\(String(format: "0x%llX", method.implementationAddress)))")
                                    }
                                }
                                if methods.count > 12 {
                                    Divider()
                                    Button("Browse All \(methods.count) Methods…", systemImage: "magnifyingglass") {
                                        showMethodsSheet = true
                                    }
                                }
                            } label: {
                                Label("Disassemble Methods (\(methods.count))", systemImage: "cpu")
                                    .font(.caption2.weight(.semibold))
                            }
                            .buttonStyle(.glassProminent)
                            .controlSize(.small)
                        }

                        if let sup = superclassMatch {
                            NavigationLink {
                                LCObjCHeaderDetailView(
                                    title: "\(sup.name).h",
                                    target: .objcClass(sup),
                                    superclassName: sup.superclassName,
                                    protocols: sup.protocols,
                                    memberSummary: "\(sup.properties.count) props · \(sup.instanceMethods.count + sup.classMethods.count) methods",
                                    allClasses: allClasses,
                                    allProtocols: allProtocols,
                                    onShareHeaderFile: onShareHeaderFile,
                                    onJumpToDisassembly: onJumpToDisassembly
                                )
                            } label: {
                                Label("Super: \(sup.name)", systemImage: "arrow.up.right")
                                    .font(.caption2.monospaced().weight(.semibold))
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                        }
                        ForEach(protocols, id: \.self) { protoName in
                            if let proto = allProtocols.first(where: { $0.name == protoName }) {
                                NavigationLink {
                                    LCObjCHeaderDetailView(
                                        title: "\(proto.name)-Protocol.h",
                                        target: .objcProtocol(proto),
                                        superclassName: nil,
                                        protocols: proto.adoptedProtocols,
                                        memberSummary: "\(proto.properties.count) props",
                                        allClasses: allClasses,
                                        allProtocols: allProtocols,
                                        onShareHeaderFile: onShareHeaderFile,
                                        onJumpToDisassembly: onJumpToDisassembly
                                    )
                                } label: {
                                    Text("<\(protoName)>")
                                        .font(.caption2.monospaced())
                                }
                                .buttonStyle(.glass)
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }

            HStack {
                Text(memberSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 4)

            if isRendering && headerCode.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if headerCode.isEmpty {
                ContentUnavailableView("Unable to render header", systemImage: "doc.text")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView([.vertical, .horizontal]) {
                    Text(headerCode)
                        .font(.system(size: 12, design: .monospaced))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: true, vertical: false)
                        .textSelection(.enabled)
                        .padding()
                }
                .environment(\.layoutDirection, .leftToRight)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = headerCode
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }

                Button {
                    Task {
                        let stem = (title as NSString).deletingPathExtension
                        let code = headerCode
                        do {
                            let url = try await lcRunOffMain {
                                try LCMachOExportService.exportSingleHeader(name: stem, content: code)
                            }
                            onShareHeaderFile(url)
                        } catch {
                            exportError = error.localizedDescription
                        }
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
            }
        }
        .alert("Export Failed", isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
        .sheet(isPresented: $showMethodsSheet) {
            LCObjCMethodIMPJumpSheet(
                headerTitle: title,
                methods: disassembleableMethods,
                onSelectIMP: { addr in
                    showMethodsSheet = false
                    jumpToMethodIMP(addr)
                }
            )
        }
        .task(id: title) {
            guard headerCode.isEmpty else {
                isRendering = false
                return
            }
            isRendering = true
            defer { isRendering = false }
            let renderTarget = target
            headerCode = (try? await lcRunOffMain { renderTarget.render() }) ?? ""
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.4))
            copied = false
        }
    }
}

private struct LCObjCMethodIMPJumpSheet: View {
    let headerTitle: String
    let methods: [LCObjCMethodInfo]
    let onSelectIMP: (UInt64) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var filteredMethods: [LCObjCMethodInfo] = []

    var body: some View {
        NavigationStack {
            Group {
                if filteredMethods.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else {
                    List(filteredMethods) { method in
                        Button {
                            onSelectIMP(method.implementationAddress)
                        } label: {
                            HStack(spacing: 8) {
                                Text(method.isClassMethod ? "+" : "-")
                                    .font(.caption.monospaced().weight(.bold))
                                    .foregroundStyle(method.isClassMethod ? .purple : .accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(method.name)
                                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    Text(String(format: "IMP 0x%llX", method.implementationAddress))
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "cpu")
                                    .font(.caption)
                                    .foregroundStyle(.tint)
                            }
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("Method IMPs")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Filter \(headerTitle) methods")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
            }
            .onAppear {
                recomputeFilter()
            }
            .onChange(of: query) {
                recomputeFilter()
            }
        }
    }

    private func recomputeFilter() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            filteredMethods = methods
            return
        }
        filteredMethods = methods.filter { method in
            method.name.localizedCaseInsensitiveContains(q)
                || String(format: "0x%llX", method.implementationAddress).localizedCaseInsensitiveContains(q)
        }
    }
}

private struct LCSwiftTypeDetailView: View {
    let type: LCSwiftTypeInfo
    var conformances: [LCSwiftConformanceInfo] = []
    var associatedTypes: [LCSwiftAssociatedTypeInfo] = []
    @State private var copied = false

    private var declarationText: String {
        let protoList = Array(Set(conformances.map(\.protocolName))).sorted()
        let headerSuffix = protoList.isEmpty ? "" : ": \(protoList.joined(separator: ", "))"
        var lines = ["\(type.kind.rawValue) \(type.name)\(headerSuffix) {"]
        for field in type.fields {
            if type.kind == .enumType {
                let ind = field.isIndirect ? "indirect " : ""
                lines.append(field.typeName == "Any" ? "    \(ind)case \(field.name)" : "    \(ind)case \(field.name)(\(field.typeName))")
            } else {
                lines.append("    \(field.isMutable ? "var" : "let") \(field.name): \(field.typeName)")
            }
        }
        for assoc in associatedTypes {
            let sorted = assoc.mappings.sorted { $0.key < $1.key }
            for (k, v) in sorted {
                lines.append("    typealias \(k) = \(v) // \(assoc.protocolName)")
            }
        }
        lines.append("}")
        return lines.joined(separator: "\n")
    }

    var body: some View {
        List {
            Section("Declaration") {
                ScrollView(.horizontal, showsIndicators: true) {
                    Text(declarationText)
                        .font(.system(size: 12, design: .monospaced))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: true, vertical: false)
                        .textSelection(.enabled)
                        .padding(.vertical, 4)
                }
                .environment(\.layoutDirection, .leftToRight)
            }

            if !conformances.isEmpty {
                Section("Protocol Conformances (\(conformances.count))") {
                    ForEach(conformances) { conf in
                        LCSwiftConformanceRow(conformance: conf)
                    }
                }
            }

            if !associatedTypes.isEmpty {
                Section("Associated Types (\(associatedTypes.count))") {
                    ForEach(associatedTypes) { assoc in
                        LCSwiftAssociatedTypeRow(associatedType: assoc)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(type.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = declarationText
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
            }
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.4))
            copied = false
        }
    }
}
