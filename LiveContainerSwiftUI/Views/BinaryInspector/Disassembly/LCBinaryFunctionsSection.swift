//
//  LCBinaryFunctionsSection.swift
//  LiveContainerSwiftUI
//
//  Functions & ARM64 Disassembly tab for LiveContainer's Binary Inspector:
//  lazy `LC_FUNCTION_STARTS` + symbol/ObjC IMP map indexing, searchable
//  function list, syntax-colored ARM64 disassembly with branch-target jump
//  breadcrumbs, raw hex word toggle, and cross-references (Xrefs) sheet.
//

import Observation
import SwiftUI
import UIKit

/// Indexed function row model for the Binary Inspector Functions tab.
struct LCBinaryFunctionEntry: Identifiable, Hashable, Sendable {
    var id: UInt64 { address }
    let address: UInt64
    let size: UInt64?
    let displayName: String
    let isNamed: Bool
    let hexAddress: String
    let searchHaystack: String

    var formattedSize: String? {
        guard let size, size > 0 else { return nil }
        if size < 1024 {
            return "\(size) B"
        }
        return ByteCountFormatter.string(
            fromByteCount: Int64(min(size, UInt64(Int64.max))),
            countStyle: .file
        )
    }
}

private struct LCBinaryXrefsTarget: Identifiable, Equatable {
    var id: UInt64 { address }
    let address: UInt64
    let label: String?
}

private struct LCDisasmBreadcrumb: Identifiable, Hashable {
    let id: Int
    let address: UInt64
}

private struct LCBinaryFunctionIndexPayload: Sendable {
    let functionStarts: [LCMachOFunctionStart]
    let symbolMap: [UInt64: String]
    let stringMap: [UInt64: String]
    let entries: [LCBinaryFunctionEntry]
    let namedCount: Int
}

@MainActor
@Observable
private final class LCBinaryFunctionsViewModel {
    private(set) var loadedSliceKey: String?
    private(set) var isLoadingIndex = false
    private(set) var indexError: String?

    private(set) var functionStarts: [LCMachOFunctionStart] = []
    private(set) var symbolMap: [UInt64: String] = [:]
    private(set) var stringMap: [UInt64: String] = [:]
    private(set) var allEntries: [LCBinaryFunctionEntry] = [] {
        didSet { recomputeFilteredEntries() }
    }
    private(set) var namedCount = 0

    var searchQuery = "" {
        didSet { recomputeFilteredEntries() }
    }
    var namedOnly = false {
        didSet { recomputeFilteredEntries() }
    }
    private(set) var filteredEntries: [LCBinaryFunctionEntry] = []
    private(set) var visibleEntries: [LCBinaryFunctionEntry] = []

    private(set) var navigationStack: [LCDisasmBreadcrumb] = []
    private var nextBreadcrumbID = 1
    private(set) var disassemblyResult: LCARM64DisassemblyResult?
    private(set) var isDisassembling = false
    private(set) var disassemblyError: String?

    var showRawBytes = false
    var xrefsTarget: LCBinaryXrefsTarget?

    static let maxDisplayedFunctions = 2000

    var activeAddress: UInt64? {
        navigationStack.last?.address
    }

    var parsedDirectHexQuery: UInt64? {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("0x"), trimmed.count >= 4 else { return nil }
        return UInt64(trimmed.dropFirst(2), radix: 16)
    }

    func resetForNewSlice() {
        loadedSliceKey = nil
        isLoadingIndex = false
        indexError = nil
        functionStarts = []
        symbolMap = [:]
        stringMap = [:]
        allEntries = []
        namedCount = 0
        navigationStack = []
        disassemblyResult = nil
        isDisassembling = false
        disassemblyError = nil
        xrefsTarget = nil
    }

    func applyIndex(_ payload: LCBinaryFunctionIndexPayload, sliceKey: String) {
        functionStarts = payload.functionStarts
        symbolMap = payload.symbolMap
        stringMap = payload.stringMap
        namedCount = payload.namedCount
        allEntries = payload.entries
        loadedSliceKey = sliceKey
        indexError = nil
        isLoadingIndex = false
    }

    func setIndexLoading() {
        isLoadingIndex = true
        indexError = nil
    }

    func setIndexError(_ message: String) {
        indexError = message
        isLoadingIndex = false
    }

    func pushAddress(_ address: UInt64, resetStack: Bool) {
        if resetStack {
            let item = LCDisasmBreadcrumb(id: nextBreadcrumbID, address: address)
            nextBreadcrumbID += 1
            navigationStack = [item]
        } else if navigationStack.last?.address != address {
            let item = LCDisasmBreadcrumb(id: nextBreadcrumbID, address: address)
            nextBreadcrumbID += 1
            navigationStack.append(item)
        }
    }

    func popToPrevious() {
        guard !navigationStack.isEmpty else { return }
        navigationStack.removeLast()
        if navigationStack.isEmpty {
            disassemblyResult = nil
            disassemblyError = nil
        }
    }

    func popToBreadcrumb(id: Int) {
        guard let idx = navigationStack.firstIndex(where: { $0.id == id }) else { return }
        navigationStack = Array(navigationStack.prefix(idx + 1))
    }

    func closeDisassembly() {
        navigationStack = []
        disassemblyResult = nil
        disassemblyError = nil
        isDisassembling = false
    }

    func setDisassembling() {
        isDisassembling = true
        disassemblyError = nil
    }

    func setDisassemblyResult(_ result: LCARM64DisassemblyResult) {
        disassemblyResult = result
        disassemblyError = nil
        isDisassembling = false
    }

    func setDisassemblyError(_ message: String) {
        disassemblyResult = nil
        disassemblyError = message
        isDisassembling = false
    }

    func shortLabel(for address: UInt64) -> String {
        if let name = symbolMap[address], !name.isEmpty {
            return name
        }
        return String(format: "sub_%llX", address)
    }

    private func recomputeFilteredEntries() {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let strippedHex = trimmed.hasPrefix("0x") ? String(trimmed.dropFirst(2)) : trimmed

        let matched: [LCBinaryFunctionEntry]
        if trimmed.isEmpty && !namedOnly {
            matched = allEntries
        } else {
            matched = allEntries.filter { entry in
                if namedOnly && !entry.isNamed {
                    return false
                }
                guard !trimmed.isEmpty else { return true }
                return entry.searchHaystack.contains(trimmed)
                    || (!strippedHex.isEmpty && entry.searchHaystack.contains(strippedHex))
            }
        }
        filteredEntries = matched
        if matched.count > Self.maxDisplayedFunctions {
            visibleEntries = Array(matched.prefix(Self.maxDisplayedFunctions))
        } else {
            visibleEntries = matched
        }
    }
}

/// Functions & ARM64 Disassembly tab inside ``LCBinaryInspectorView``.
struct LCBinaryFunctionsSection: View {
    let context: LCMachOParsedSliceContext
    let rootURL: URL?
    let needsSecurityScope: Bool
    let cachedObjCDump: LCObjCDumpResult?
    let cachedSymbols: LCMachOSymbolsResult?
    let cachedStrings: LCMachOStringsResult?
    @Binding var jumpAddress: UInt64?

    @State private var model = LCBinaryFunctionsViewModel()
    @State private var copiedDisassembly = false
    @State private var reloadToken = 0

    private var sliceKey: String {
        "\(context.overview.fileURL.path)#\(context.overview.selectedSlice.index)"
    }

    private var isARM64Slice: Bool {
        context.overview.selectedSlice.is64Bit
            && context.overview.header.architectureName.lowercased().contains("arm64")
    }

    var body: some View {
        @Bindable var bindableModel = model

        VStack(spacing: 0) {
            if context.overview.header.isEncrypted {
                ContentUnavailableView(
                    "Encrypted Binary",
                    systemImage: "lock.shield.fill",
                    description: Text(LCMachOInspectorError.encryptedBinaryCannotDump.localizedDescription)
                )
            } else if !isARM64Slice {
                ContentUnavailableView(
                    "ARM64 Slice Required",
                    systemImage: "cpu",
                    description: Text("Native ARM64 disassembly is available for 64-bit arm64 slices (selected slice: \(context.overview.header.architectureName)).")
                )
            } else if model.isLoadingIndex && model.loadedSliceKey != sliceKey {
                ProgressView("Indexing functions & symbols…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let indexError = model.indexError, model.allEntries.isEmpty && model.activeAddress == nil {
                ContentUnavailableView {
                    Label("Function Indexing Failed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(indexError)
                } actions: {
                    Button("Retry") {
                        reloadToken += 1
                    }
                    .buttonStyle(.glassProminent)
                }
            } else if let activeAddress = model.activeAddress {
                LCBinaryDisassemblyPane(
                    activeAddress: activeAddress,
                    navigationStack: model.navigationStack,
                    result: model.disassemblyResult,
                    isDisassembling: model.isDisassembling,
                    errorMessage: model.disassemblyError,
                    showRawBytes: $bindableModel.showRawBytes,
                    resolveLabel: { model.shortLabel(for: $0) },
                    onBack: { model.popToPrevious() },
                    onSelectBreadcrumb: { model.popToBreadcrumb(id: $0) },
                    onCloseToList: { model.closeDisassembly() },
                    onJumpToTarget: { target in
                        model.pushAddress(target, resetStack: false)
                    },
                    onOpenXrefs: { addr, label in
                        model.xrefsTarget = LCBinaryXrefsTarget(address: addr, label: label)
                    },
                    onRetry: {
                        Task { await disassemble(address: activeAddress) }
                    }
                )
            } else {
                LCBinaryFunctionListView(
                    entries: model.visibleEntries,
                    totalMatched: model.filteredEntries.count,
                    totalCount: model.allEntries.count,
                    namedCount: model.namedCount,
                    searchQuery: model.searchQuery,
                    namedOnly: $bindableModel.namedOnly,
                    directHexAddress: model.parsedDirectHexQuery,
                    onSelectFunction: { address in
                        model.pushAddress(address, resetStack: true)
                    },
                    onFindXrefs: { address, label in
                        model.xrefsTarget = LCBinaryXrefsTarget(address: address, label: label)
                    }
                )
            }
        }
        .searchable(
            text: $bindableModel.searchQuery,
            prompt: "Search functions by name or 0x address"
        )
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let activeAddress = model.activeAddress {
                    let targetAddr = model.disassemblyResult?.startAddress ?? activeAddress
                    let targetLabel = model.disassemblyResult?.functionName ?? model.symbolMap[targetAddr]
                    Button {
                        model.xrefsTarget = LCBinaryXrefsTarget(address: targetAddr, label: targetLabel)
                    } label: {
                        Label("Xrefs", systemImage: "arrow.triangle.branch")
                    }

                    Button {
                        copyCurrentDisassembly()
                    } label: {
                        Label(
                            copiedDisassembly ? "Copied" : "Copy",
                            systemImage: copiedDisassembly ? "checkmark" : "doc.on.doc"
                        )
                    }
                    .disabled(model.disassemblyResult?.instructions.isEmpty ?? true)
                }
            }
        }
        .sheet(item: $bindableModel.xrefsTarget) { target in
            LCBinaryXrefsSheetView(
                context: context,
                rootURL: rootURL,
                needsSecurityScope: needsSecurityScope,
                targetAddress: target.address,
                targetLabel: target.label,
                functionStarts: model.functionStarts,
                symbolMap: model.symbolMap,
                onJumpToAddress: { fromAddr in
                    model.pushAddress(fromAddr, resetStack: false)
                }
            )
        }
        .task(id: "\(sliceKey)#\(reloadToken)") {
            await loadFunctionIndexIfNeeded()
        }
        .task(id: "\(sliceKey)#\(model.activeAddress.map(String.init) ?? "none")") {
            guard let target = model.activeAddress,
                  model.loadedSliceKey == sliceKey else { return }
            await disassemble(address: target)
        }
        .onChange(of: jumpAddress) {
            consumePendingJumpIfReady()
        }
        .task(id: copiedDisassembly) {
            guard copiedDisassembly else { return }
            try? await Task.sleep(for: .seconds(1.4))
            copiedDisassembly = false
        }
    }

    // MARK: - Background Loaders

    private func loadFunctionIndexIfNeeded() async {
        guard !context.overview.header.isEncrypted, isARM64Slice else { return }
        if model.loadedSliceKey == sliceKey {
            consumePendingJumpIfReady()
            return
        }

        if model.loadedSliceKey != nil && model.loadedSliceKey != sliceKey {
            model.resetForNewSlice()
        }

        model.setIndexLoading()

        let ctx = context
        let sRoot = rootURL
        let scope = needsSecurityScope
        let preloadedObjC = cachedObjCDump
        let preloadedSymbols = cachedSymbols
        let preloadedStrings = cachedStrings
        let currentSliceKey = sliceKey

        do {
            let payload = try await lcRunOffMain { () throws -> LCBinaryFunctionIndexPayload in
                try Task.checkCancellation()
                let starts = try LCMachOFunctionStartsParser.extractFunctionStarts(
                    context: ctx,
                    rootURL: sRoot,
                    needsSecurityScope: scope
                )

                try Task.checkCancellation()
                let symbolsRes: LCMachOSymbolsResult?
                if let preloadedSymbols {
                    symbolsRes = preloadedSymbols
                } else {
                    symbolsRes = try? LCMachOSymbolsParser.parseSymbols(
                        context: ctx,
                        rootURL: sRoot,
                        needsSecurityScope: scope
                    )
                }

                try Task.checkCancellation()
                let objcRes: LCObjCDumpResult?
                if let preloadedObjC {
                    objcRes = preloadedObjC
                } else if !ctx.overview.header.isEncrypted {
                    objcRes = try? LCMachOObjCDumper.dumpMetadata(
                        context: ctx,
                        rootURL: sRoot,
                        needsSecurityScope: scope
                    )
                } else {
                    objcRes = nil
                }

                try Task.checkCancellation()
                let stringsRes: LCMachOStringsResult?
                if let preloadedStrings {
                    stringsRes = preloadedStrings
                } else if !ctx.overview.header.isEncrypted {
                    stringsRes = try? LCMachOStringsParser.extractStrings(
                        context: ctx,
                        rootURL: sRoot,
                        needsSecurityScope: scope,
                        maxSectionBytes: 2 * 1024 * 1024,
                        maxStrings: 25_000
                    )
                } else {
                    stringsRes = nil
                }

                var symbolMap: [UInt64: String] = [:]
                if let symbolsRes {
                    symbolMap.reserveCapacity(symbolsRes.symbols.count)
                    for sym in symbolsRes.symbols where sym.address != 0 {
                        let candidate = sym.demangledName.isEmpty ? sym.rawName : sym.demangledName
                        guard !candidate.isEmpty else { continue }
                        if symbolMap[sym.address] == nil || sym.scope == .exported {
                            symbolMap[sym.address] = candidate
                        }
                    }
                }

                // ObjC method IMPs give readable `-[Class sel:]` names even in stripped binaries.
                if let objcRes {
                    for cls in objcRes.classes {
                        for m in cls.classMethods where m.implementationAddress != 0 {
                            symbolMap[m.implementationAddress] = "+[\(cls.name) \(m.name)]"
                        }
                        for m in cls.instanceMethods where m.implementationAddress != 0 {
                            symbolMap[m.implementationAddress] = "-[\(cls.name) \(m.name)]"
                        }
                    }
                    for cat in objcRes.categories {
                        for m in cat.classMethods where m.implementationAddress != 0 {
                            symbolMap[m.implementationAddress] = "+[\(cat.className)(\(cat.name)) \(m.name)]"
                        }
                        for m in cat.instanceMethods where m.implementationAddress != 0 {
                            symbolMap[m.implementationAddress] = "-[\(cat.className)(\(cat.name)) \(m.name)]"
                        }
                    }
                }

                var stringMap: [UInt64: String] = [:]
                if let stringsRes {
                    stringMap.reserveCapacity(stringsRes.entries.count)
                    for entry in stringsRes.entries where entry.vmAddress != 0 {
                        stringMap[entry.vmAddress] = entry.value
                    }
                }

                var entries: [LCBinaryFunctionEntry] = []
                var namedCount = 0

                if !starts.isEmpty {
                    entries.reserveCapacity(starts.count)
                    for fn in starts {
                        let resolved = symbolMap[fn.startAddress]
                        let isNamed = resolved != nil
                        if isNamed { namedCount += 1 }
                        let hex = String(format: "0x%llX", fn.startAddress)
                        let display = resolved ?? String(format: "sub_%llX", fn.startAddress)
                        entries.append(LCBinaryFunctionEntry(
                            address: fn.startAddress,
                            size: fn.size,
                            displayName: display,
                            isNamed: isNamed,
                            hexAddress: hex,
                            searchHaystack: "\(display.lowercased()) \(hex.lowercased())"
                        ))
                    }
                } else {
                    // Fallback when LC_FUNCTION_STARTS is absent: surface executable symbols/IMPs.
                    let textRanges: [(UInt64, UInt64)] = ctx.overview.segments
                        .filter { $0.name == "__TEXT" }
                        .map { ($0.vmAddress, $0.vmAddress &+ $0.vmSize) }
                    let sortedAddrs = symbolMap.keys.sorted()
                    entries.reserveCapacity(sortedAddrs.count)
                    for addr in sortedAddrs {
                        let inText = textRanges.isEmpty || textRanges.contains { addr >= $0.0 && addr < $0.1 }
                        guard inText, let name = symbolMap[addr] else { continue }
                        namedCount += 1
                        let hex = String(format: "0x%llX", addr)
                        entries.append(LCBinaryFunctionEntry(
                            address: addr,
                            size: nil,
                            displayName: name,
                            isNamed: true,
                            hexAddress: hex,
                            searchHaystack: "\(name.lowercased()) \(hex.lowercased())"
                        ))
                    }
                }

                return LCBinaryFunctionIndexPayload(
                    functionStarts: starts,
                    symbolMap: symbolMap,
                    stringMap: stringMap,
                    entries: entries,
                    namedCount: namedCount
                )
            }

            if !Task.isCancelled {
                model.applyIndex(payload, sliceKey: currentSliceKey)
                consumePendingJumpIfReady()
            }
        } catch {
            if !Task.isCancelled {
                model.setIndexError(error.localizedDescription)
            }
        }
    }

    private func consumePendingJumpIfReady() {
        guard model.loadedSliceKey == sliceKey, let target = jumpAddress else { return }
        jumpAddress = nil
        model.pushAddress(target, resetStack: true)
    }

    private func disassemble(address: UInt64) async {
        model.setDisassembling()

        let ctx = context
        let scopeRoot = rootURL ?? context.overview.fileURL
        let scope = needsSecurityScope
        let starts = model.functionStarts
        let syms = model.symbolMap
        let strs = model.stringMap

        do {
            let result = try await lcRunOffMain {
                try LCARM64Disassembler.disassembleFunction(
                    context: ctx,
                    rootURL: scopeRoot,
                    needsSecurityScope: scope,
                    targetAddress: address,
                    functionStarts: starts,
                    symbolMap: syms,
                    stringMap: strs,
                    maxInstructions: 1000
                )
            }
            if !Task.isCancelled {
                model.setDisassemblyResult(result)
            }
        } catch {
            if !Task.isCancelled {
                model.setDisassemblyError(error.localizedDescription)
            }
        }
    }

    private func copyCurrentDisassembly() {
        guard let result = model.disassemblyResult else { return }
        let title = result.functionName ?? model.shortLabel(for: result.startAddress)
        var lines: [String] = [
            String(format: "; %@ (0x%llX - 0x%llX)", title, result.startAddress, result.endAddress)
        ]
        lines.reserveCapacity(result.instructions.count + 1)
        for insn in result.instructions {
            lines.append(insn.formattedLine)
        }
        UIPasteboard.general.string = lines.joined(separator: "\n")
        copiedDisassembly = true
    }
}

// MARK: - Function List View

private struct LCBinaryFunctionListView: View {
    let entries: [LCBinaryFunctionEntry]
    let totalMatched: Int
    let totalCount: Int
    let namedCount: Int
    let searchQuery: String
    @Binding var namedOnly: Bool
    let directHexAddress: UInt64?
    let onSelectFunction: (UInt64) -> Void
    let onFindXrefs: (UInt64, String?) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if totalCount > 0 {
                HStack(spacing: 8) {
                    Button("All (\(totalCount))") {
                        namedOnly = false
                    }
                    .buttonStyle(.glass)
                    .controlSize(.mini)
                    .tint(namedOnly ? .secondary : .accentColor)

                    Button("Named (\(namedCount))") {
                        namedOnly = true
                    }
                    .buttonStyle(.glass)
                    .controlSize(.mini)
                    .tint(namedOnly ? .accentColor : .secondary)

                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }

            if entries.isEmpty && directHexAddress == nil {
                if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView.search(text: searchQuery)
                } else {
                    ContentUnavailableView(
                        "No Functions Found",
                        systemImage: "function",
                        description: Text("This slice does not contain LC_FUNCTION_STARTS entries or executable function symbols.")
                    )
                }
            } else {
                List {
                    if let hexAddr = directHexAddress {
                        Section("Direct Jump") {
                            Button {
                                onSelectFunction(hexAddr)
                            } label: {
                                Label(
                                    String(format: "Disassemble 0x%llX", hexAddr),
                                    systemImage: "arrow.right.circle.fill"
                                )
                                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                            }
                        }
                    }

                    if !entries.isEmpty {
                        Section {
                            ForEach(entries) { entry in
                                LCBinaryFunctionRow(
                                    entry: entry,
                                    onTap: { onSelectFunction(entry.address) },
                                    onFindXrefs: { onFindXrefs(entry.address, entry.isNamed ? entry.displayName : nil) }
                                )
                            }
                        } header: {
                            Text("Showing \(entries.count) of \(totalMatched) functions")
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
    }
}

private struct LCBinaryFunctionRow: View {
    let entry: LCBinaryFunctionEntry
    let onTap: () -> Void
    let onFindXrefs: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.displayName)
                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                        .foregroundStyle(entry.isNamed ? .primary : .secondary)
                        .lineLimit(2)

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }

                HStack(spacing: 8) {
                    Text(entry.hexAddress)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)

                    if let formattedSize = entry.formattedSize {
                        Text(formattedSize)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.teal)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.teal.opacity(0.14), in: .capsule)
                    }
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Disassemble", systemImage: "cpu") {
                onTap()
            }
            Button("Find Xrefs", systemImage: "arrow.triangle.branch") {
                onFindXrefs()
            }
            Button("Copy Name", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = entry.displayName
            }
            Button("Copy Address", systemImage: "number") {
                UIPasteboard.general.string = entry.hexAddress
            }
        }
    }
}

// MARK: - ARM64 Disassembly Pane

private struct LCBinaryDisassemblyPane: View {
    let activeAddress: UInt64
    let navigationStack: [LCDisasmBreadcrumb]
    let result: LCARM64DisassemblyResult?
    let isDisassembling: Bool
    let errorMessage: String?
    @Binding var showRawBytes: Bool
    let resolveLabel: (UInt64) -> String
    let onBack: () -> Void
    let onSelectBreadcrumb: (Int) -> Void
    let onCloseToList: () -> Void
    let onJumpToTarget: (UInt64) -> Void
    let onOpenXrefs: (UInt64, String?) -> Void
    let onRetry: () -> Void

    private var headerTitle: String {
        if let name = result?.functionName, !name.isEmpty {
            return name
        }
        return resolveLabel(result?.startAddress ?? activeAddress)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top navigation & controls bar
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if navigationStack.count > 1 {
                        Button(action: onBack) {
                            Label("Back", systemImage: "chevron.left")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)

                        Button("Functions", action: onCloseToList)
                            .font(.caption.weight(.medium))
                            .buttonStyle(.glass)
                            .controlSize(.small)
                    } else {
                        Button(action: onCloseToList) {
                            Label("Functions", systemImage: "chevron.left")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    }

                    Spacer(minLength: 4)

                    Button {
                        showRawBytes.toggle()
                    } label: {
                        Label("Bytes", systemImage: "number")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .tint(showRawBytes ? .accentColor : .secondary)
                }

                // Breadcrumb trail when jumping across branch targets
                if navigationStack.count > 1 {
                    let firstID = navigationStack.first?.id
                    let lastID = navigationStack.last?.id
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(navigationStack) { crumb in
                                HStack(spacing: 4) {
                                    if crumb.id != firstID {
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    Button {
                                        onSelectBreadcrumb(crumb.id)
                                    } label: {
                                        Text(resolveLabel(crumb.address))
                                            .font(.system(size: 10, weight: crumb.id == lastID ? .bold : .medium, design: .monospaced))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .frame(maxWidth: 160)
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(crumb.id == lastID ? .primary : .secondary)
                                }
                            }
                        }
                    }
                }

                // Current function metadata banner
                VStack(alignment: .leading, spacing: 2) {
                    Text(headerTitle)
                        .font(.system(.caption, design: .monospaced).weight(.bold))
                        .lineLimit(2)
                        .textSelection(.enabled)

                    if let result {
                        HStack(spacing: 8) {
                            Text(String(format: "0x%llX – 0x%llX", result.startAddress, result.endAddress))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)

                            Text("\(result.instructions.count) insns")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)

                            if result.truncated {
                                Text("Truncated")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(.orange.opacity(0.14), in: .capsule)
                            }
                        }
                    } else {
                        Text(String(format: "0x%llX", activeAddress))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)

            Divider()

            // Disassembly listing
            if isDisassembling {
                ProgressView("Disassembling ARM64 instructions…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage {
                ContentUnavailableView {
                    Label("Disassembly Failed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("Retry", action: onRetry)
                        .buttonStyle(.glassProminent)
                }
            } else if let result, !result.instructions.isEmpty {
                ScrollViewReader { proxy in
                    List {
                        ForEach(result.instructions) { instruction in
                            LCARM64InstructionRow(
                                instruction: instruction,
                                showRawBytes: showRawBytes,
                                isHighlighted: instruction.address == activeAddress && activeAddress != result.startAddress,
                                onJumpToTarget: onJumpToTarget,
                                onFindXrefs: { addr in
                                    onOpenXrefs(addr, resolveLabel(addr))
                                }
                            )
                            .id(instruction.id)
                            .listRowInsets(EdgeInsets(top: 3, leading: 10, bottom: 3, trailing: 10))
                            .listRowSeparatorTint(.secondary.opacity(0.18))
                        }
                    }
                    .listStyle(.plain)
                    .environment(\.layoutDirection, .leftToRight)
                    .onAppear {
                        if activeAddress != result.startAddress,
                           result.instructions.contains(where: { $0.address == activeAddress }) {
                            proxy.scrollTo(activeAddress, anchor: .center)
                        }
                    }
                    .onChange(of: result.startAddress) {
                        if activeAddress != result.startAddress,
                           result.instructions.contains(where: { $0.address == activeAddress }) {
                            proxy.scrollTo(activeAddress, anchor: .center)
                        }
                    }
                }
            } else {
                ContentUnavailableView(
                    "No Instructions Decoded",
                    systemImage: "cpu",
                    description: Text(String(format: "No executable ARM64 instructions found at 0x%llX.", activeAddress))
                )
            }
        }
    }
}

private struct LCARM64InstructionRow: View {
    let instruction: LCARM64Instruction
    let showRawBytes: Bool
    let isHighlighted: Bool
    let onJumpToTarget: (UInt64) -> Void
    let onFindXrefs: (UInt64) -> Void

    private var addressString: String {
        String(format: "0x%llX", instruction.address)
    }

    private var rawWordString: String {
        String(format: "%08X", instruction.rawWord)
    }

    private var operandsAndAnnotationText: Text {
        let operandsText = Text(instruction.operands)
            .foregroundStyle(instruction.branchTarget != nil ? Color.accentColor : Color.primary)
        if let annotation = instruction.annotation, !annotation.isEmpty {
            let prefix = instruction.operands.isEmpty ? "; " : "  ; "
            let annotationText = Text("\(prefix)\(annotation)")
                .foregroundStyle(Color.secondary)
            return Text("\(operandsText)\(annotationText)")
        }
        return operandsText
    }

    private var mnemonicColor: Color {
        let m = instruction.mnemonic.lowercased()
        if m == "ret" || m == "retaa" || m == "retab"
            || m.hasPrefix("pac") || m.hasPrefix("aut")
            || m.hasPrefix("xpac") || m == "bti" {
            return .purple
        }
        if m == "b" || m == "bl" || m == "br" || m == "blr"
            || m.hasPrefix("b.")
            || m == "cbz" || m == "cbnz"
            || m == "tbz" || m == "tbnz"
            || m.hasPrefix("blra") || m.hasPrefix("bra") {
            return .accentColor
        }
        if m.hasPrefix("ld") || m.hasPrefix("st")
            || m == "adr" || m == "adrp" || m == "prfm" {
            return .teal
        }
        return .primary
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(addressString)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)

            if showRawBytes {
                Text(rawWordString)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            Text(instruction.mnemonic)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(mnemonicColor)
                .frame(minWidth: 50, alignment: .leading)

            operandsAndAnnotationText
                .font(.system(size: 11, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 2)

            if instruction.branchTarget != nil {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tint)
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, isHighlighted ? 4 : 0)
        .background(
            isHighlighted ? Color.accentColor.opacity(0.14) : Color.clear,
            in: .rect(cornerRadius: 6)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if let target = instruction.branchTarget {
                onJumpToTarget(target)
            }
        }
        .contextMenu {
            if let target = instruction.branchTarget {
                Button(String(format: "Jump to 0x%llX", target), systemImage: "arrow.right.circle") {
                    onJumpToTarget(target)
                }
                Button("Find Xrefs to Branch Target", systemImage: "arrow.triangle.branch") {
                    onFindXrefs(target)
                }
            }
            Button("Find Xrefs to \(addressString)", systemImage: "arrow.triangle.branch") {
                onFindXrefs(instruction.address)
            }
            Button("Copy Instruction Line", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = instruction.formattedLine
            }
            Button("Copy Address", systemImage: "number") {
                UIPasteboard.general.string = addressString
            }
        }
    }
}
