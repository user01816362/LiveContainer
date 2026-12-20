//
//  LCDumpTargetExtractors.swift
//  LiveContainerSwiftUI
//
//  Streaming per-target extractors for function starts, Objective-C headers,
//  Swift metadata, symbols, and categorized strings.
//

import Foundation

// MARK: - Single-Target Metadata Extractors

extension LCDumpStore {

    struct TargetExtractionContext {
        let target: LCMachOTargetItem
        let slug: String
        let isPrimaryTarget: Bool
        let profile: LCDumpProfile
        let rootURL: URL?
        let needsSecurityScope: Bool
        let targetDir: URL
        let machoDir: URL
        let sliceContext: LCMachOParsedSliceContext
        let ftsWriter: LCDumpSearchIndex.Writer
        let globalFTSBudget: Int
    }

    nonisolated static func extractTargetFunctionStarts(
        _ ctx: TargetExtractionContext,
        diagnostics targetDiagnostics: inout [String]
    ) throws -> Int {
        let (profile, context, rootURL, needsSecurityScope, machoDir) =
            (ctx.profile, ctx.sliceContext, ctx.rootURL, ctx.needsSecurityScope, ctx.machoDir)
        var functionStartsCount = 0
        if profile != .quickTriage {
            try Task.checkCancellation()
            do {
                let starts = try LCMachOFunctionStartsParser.extractFunctionStarts(
                    context: context,
                    rootURL: rootURL,
                    needsSecurityScope: needsSecurityScope,
                    maxFunctions: 200_000
                )
                functionStartsCount = starts.count
                if !starts.isEmpty {
                    let writer = LCJSONLineWriter(url: machoDir.appendingPathComponent("function_starts.jsonl"))
                    for fn in starts {
                        try Task.checkCancellation()
                        let row = LCDumpStoredFunctionStartLine(
                            startAddress: String(format: "0x%llX", fn.startAddress),
                            endAddress: fn.endAddress.map { String(format: "0x%llX", $0) },
                            size: fn.size
                        )
                        try writer.write(row)
                    }
                    try writer.finish()
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                targetDiagnostics.append("Function starts extraction skipped: \(error.localizedDescription)")
            }
        }
        return functionStartsCount
    }

    nonisolated static func extractTargetObjCMetadata(
        _ ctx: TargetExtractionContext,
        diagnostics targetDiagnostics: inout [String]
    ) throws -> (classes: Int, protocols: Int, categories: Int, hasHeaders: Bool) {
        let fm = FileManager.default
        let (target, slug, profile, rootURL, needsSecurityScope, targetDir, context, ftsWriter) =
            (ctx.target, ctx.slug, ctx.profile, ctx.rootURL, ctx.needsSecurityScope, ctx.targetDir, ctx.sliceContext, ctx.ftsWriter)
        let (overview, header) = (context.overview, context.overview.header)
        var objcClassesCount = 0
        var objcProtocolsCount = 0
        var objcCategoriesCount = 0
        var hasObjCHeaders = false

        if !header.isEncrypted && overview.selectedSlice.is64Bit && !overview.selectedSlice.isByteSwapped {
            try Task.checkCancellation()
            do {
                let objcDump = try LCMachOObjCDumper.dumpMetadata(
                    context: context,
                    rootURL: rootURL,
                    needsSecurityScope: needsSecurityScope,
                    maxClasses: 50_000,
                    maxProtocols: 16_000,
                    maxCategories: 16_000
                )
                targetDiagnostics.append(contentsOf: objcDump.diagnostics)
                objcClassesCount = objcDump.classes.count
                objcProtocolsCount = objcDump.protocols.count
                objcCategoriesCount = objcDump.categories.count

                let objcDir = targetDir.appendingPathComponent("objc", isDirectory: true)
                try fm.createDirectory(at: objcDir, withIntermediateDirectories: true)

                let writeIndividualHeaders = (profile != .quickTriage)
                var objcIndex: [LCDumpStoredObjCIndexEntry] = []
                objcIndex.reserveCapacity(objcClassesCount + objcProtocolsCount + objcCategoriesCount)
                var umbrellaRelativePaths: [String] = []

                if writeIndividualHeaders {
                    let protocolsDir = objcDir.appendingPathComponent("protocols", isDirectory: true)
                    let classesDir = objcDir.appendingPathComponent("classes", isDirectory: true)
                    let categoriesDir = objcDir.appendingPathComponent("categories", isDirectory: true)

                    if !objcDump.protocols.isEmpty {
                        try fm.createDirectory(at: protocolsDir, withIntermediateDirectories: true)
                    }
                    if !objcDump.classes.isEmpty {
                        try fm.createDirectory(at: classesDir, withIntermediateDirectories: true)
                    }
                    if !objcDump.categories.isEmpty {
                        try fm.createDirectory(at: categoriesDir, withIntermediateDirectories: true)
                    }

                    var seenProtos = Set<String>()
                    for proto in objcDump.protocols {
                        try Task.checkCancellation()
                        let fileName = uniqueFilename(
                            stem: "\(sanitizedFilename(proto.name))-Protocol",
                            ext: "h",
                            seenLowercased: &seenProtos
                        )
                        let headerText = LCMachOObjCDumper.renderHeader(for: proto, includeAddresses: true)
                        try headerText.write(
                            to: protocolsDir.appendingPathComponent(fileName),
                            atomically: true,
                            encoding: .utf8
                        )
                        let subRel = "protocols/\(fileName)"
                        let dumpRel = "targets/\(slug)/objc/\(subRel)"
                        umbrellaRelativePaths.append(subRel)

                        let methodNames = (proto.requiredClassMethods + proto.requiredInstanceMethods
                            + proto.optionalClassMethods + proto.optionalInstanceMethods).map(\.name)
                        let subtitle = "protocol · \(proto.properties.count) props · \(methodNames.count) methods"
                        objcIndex.append(LCDumpStoredObjCIndexEntry(
                            name: proto.name,
                            kind: "protocol",
                            subtitle: subtitle,
                            superclassName: nil,
                            className: nil,
                            vmAddress: String(format: "0x%llX", proto.vmAddress),
                            protocols: proto.adoptedProtocols,
                            propertyCount: proto.properties.count,
                            methodCount: methodNames.count,
                            sampleSelectors: Array(methodNames.prefix(24)),
                            relativePath: dumpRel
                        ))

                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .objc,
                            title: proto.name,
                            body: buildObjCFTSBody(
                                headerLine: "@protocol \(proto.name)",
                                protocols: proto.adoptedProtocols,
                                properties: proto.properties.map(\.name),
                                methods: methodNames
                            ),
                            relativeFilePath: dumpRel
                        )
                    }

                    var seenClasses = Set<String>()
                    for cls in objcDump.classes {
                        try Task.checkCancellation()
                        let fileName = uniqueFilename(
                            stem: sanitizedFilename(cls.name),
                            ext: "h",
                            seenLowercased: &seenClasses
                        )
                        let headerText = LCMachOObjCDumper.renderHeader(for: cls, includeAddresses: true)
                        try headerText.write(
                            to: classesDir.appendingPathComponent(fileName),
                            atomically: true,
                            encoding: .utf8
                        )
                        let subRel = "classes/\(fileName)"
                        let dumpRel = "targets/\(slug)/objc/\(subRel)"
                        umbrellaRelativePaths.append(subRel)

                        let methodNames = (cls.classMethods + cls.instanceMethods).map(\.name)
                        let superText = cls.superclassName.map { ": \($0)" } ?? "root class"
                        let subtitle = "\(superText) · \(cls.properties.count) props · \(methodNames.count) methods"
                        objcIndex.append(LCDumpStoredObjCIndexEntry(
                            name: cls.name,
                            kind: "class",
                            subtitle: subtitle,
                            superclassName: cls.superclassName,
                            className: nil,
                            vmAddress: String(format: "0x%llX", cls.vmAddress),
                            protocols: cls.protocols,
                            propertyCount: cls.properties.count,
                            methodCount: methodNames.count,
                            sampleSelectors: Array(methodNames.prefix(24)),
                            relativePath: dumpRel
                        ))

                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .objc,
                            title: cls.name,
                            body: buildObjCFTSBody(
                                headerLine: "@interface \(cls.name)\(cls.superclassName.map { " : \($0)" } ?? "")",
                                protocols: cls.protocols,
                                properties: cls.properties.map(\.name),
                                methods: methodNames
                            ),
                            relativeFilePath: dumpRel
                        )
                    }

                    var seenCategories = Set<String>()
                    for cat in objcDump.categories {
                        try Task.checkCancellation()
                        let fileName = uniqueFilename(
                            stem: "\(sanitizedFilename(cat.className))+\(sanitizedFilename(cat.name))",
                            ext: "h",
                            seenLowercased: &seenCategories
                        )
                        let headerText = LCMachOObjCDumper.renderHeader(for: cat, includeAddresses: true)
                        try headerText.write(
                            to: categoriesDir.appendingPathComponent(fileName),
                            atomically: true,
                            encoding: .utf8
                        )
                        let subRel = "categories/\(fileName)"
                        let dumpRel = "targets/\(slug)/objc/\(subRel)"
                        umbrellaRelativePaths.append(subRel)

                        let methodNames = (cat.classMethods + cat.instanceMethods).map(\.name)
                        let displayTitle = "\(cat.className) (\(cat.name))"
                        let subtitle = "category · \(cat.properties.count) props · \(methodNames.count) methods"
                        objcIndex.append(LCDumpStoredObjCIndexEntry(
                            name: displayTitle,
                            kind: "category",
                            subtitle: subtitle,
                            superclassName: nil,
                            className: cat.className,
                            vmAddress: String(format: "0x%llX", cat.vmAddress),
                            protocols: cat.protocols,
                            propertyCount: cat.properties.count,
                            methodCount: methodNames.count,
                            sampleSelectors: Array(methodNames.prefix(24)),
                            relativePath: dumpRel
                        ))

                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .objc,
                            title: displayTitle,
                            body: buildObjCFTSBody(
                                headerLine: "@interface \(cat.className) (\(cat.name))",
                                protocols: cat.protocols,
                                properties: cat.properties.map(\.name),
                                methods: methodNames
                            ),
                            relativeFilePath: dumpRel
                        )
                    }

                    if !umbrellaRelativePaths.isEmpty {
                        let umbrella = LCMachOObjCDumper.renderUmbrellaHeader(
                            binaryName: target.displayName,
                            headerRelativePaths: umbrellaRelativePaths
                        )
                        try umbrella.write(
                            to: objcDir.appendingPathComponent("Umbrella.h"),
                            atomically: true,
                            encoding: .utf8
                        )
                        hasObjCHeaders = true
                    }
                } else {
                    // Quick Triage: index only (no per-header .h file writes)
                    let indexRel = "targets/\(slug)/objc/_index.json"
                    for proto in objcDump.protocols {
                        try Task.checkCancellation()
                        let methodNames = (proto.requiredClassMethods + proto.requiredInstanceMethods
                            + proto.optionalClassMethods + proto.optionalInstanceMethods).map(\.name)
                        objcIndex.append(LCDumpStoredObjCIndexEntry(
                            name: proto.name,
                            kind: "protocol",
                            subtitle: "protocol · \(proto.properties.count) props · \(methodNames.count) methods",
                            superclassName: nil,
                            className: nil,
                            vmAddress: String(format: "0x%llX", proto.vmAddress),
                            protocols: proto.adoptedProtocols,
                            propertyCount: proto.properties.count,
                            methodCount: methodNames.count,
                            sampleSelectors: Array(methodNames.prefix(16)),
                            relativePath: nil
                        ))
                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .objc,
                            title: proto.name,
                            body: buildObjCFTSBody(
                                headerLine: "@protocol \(proto.name)",
                                protocols: proto.adoptedProtocols,
                                properties: proto.properties.map(\.name),
                                methods: methodNames
                            ),
                            relativeFilePath: indexRel
                        )
                    }
                    for cls in objcDump.classes {
                        try Task.checkCancellation()
                        let methodNames = (cls.classMethods + cls.instanceMethods).map(\.name)
                        let superText = cls.superclassName.map { ": \($0)" } ?? "root class"
                        objcIndex.append(LCDumpStoredObjCIndexEntry(
                            name: cls.name,
                            kind: "class",
                            subtitle: "\(superText) · \(cls.properties.count) props · \(methodNames.count) methods",
                            superclassName: cls.superclassName,
                            className: nil,
                            vmAddress: String(format: "0x%llX", cls.vmAddress),
                            protocols: cls.protocols,
                            propertyCount: cls.properties.count,
                            methodCount: methodNames.count,
                            sampleSelectors: Array(methodNames.prefix(16)),
                            relativePath: nil
                        ))
                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .objc,
                            title: cls.name,
                            body: buildObjCFTSBody(
                                headerLine: "@interface \(cls.name)\(cls.superclassName.map { " : \($0)" } ?? "")",
                                protocols: cls.protocols,
                                properties: cls.properties.map(\.name),
                                methods: methodNames
                            ),
                            relativeFilePath: indexRel
                        )
                    }
                    for cat in objcDump.categories {
                        try Task.checkCancellation()
                        let methodNames = (cat.classMethods + cat.instanceMethods).map(\.name)
                        let displayTitle = "\(cat.className) (\(cat.name))"
                        objcIndex.append(LCDumpStoredObjCIndexEntry(
                            name: displayTitle,
                            kind: "category",
                            subtitle: "category · \(cat.properties.count) props · \(methodNames.count) methods",
                            superclassName: nil,
                            className: cat.className,
                            vmAddress: String(format: "0x%llX", cat.vmAddress),
                            protocols: cat.protocols,
                            propertyCount: cat.properties.count,
                            methodCount: methodNames.count,
                            sampleSelectors: Array(methodNames.prefix(16)),
                            relativePath: nil
                        ))
                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .objc,
                            title: displayTitle,
                            body: buildObjCFTSBody(
                                headerLine: "@interface \(cat.className) (\(cat.name))",
                                protocols: cat.protocols,
                                properties: cat.properties.map(\.name),
                                methods: methodNames
                            ),
                            relativeFilePath: indexRel
                        )
                    }
                }

                try writeJSON(objcIndex, to: objcDir.appendingPathComponent("_index.json"))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                targetDiagnostics.append("Objective-C metadata skipped: \(error.localizedDescription)")
            }
        }
        return (objcClassesCount, objcProtocolsCount, objcCategoriesCount, hasObjCHeaders)
    }

    nonisolated static func extractTargetSwiftMetadata(
        _ ctx: TargetExtractionContext,
        diagnostics targetDiagnostics: inout [String]
    ) throws -> (types: Int, conformances: Int, associatedTypes: Int, hasFiles: Bool) {
        let fm = FileManager.default
        let (target, slug, profile, rootURL, needsSecurityScope, targetDir, context, ftsWriter, globalFTSBudget) =
            (ctx.target, ctx.slug, ctx.profile, ctx.rootURL, ctx.needsSecurityScope, ctx.targetDir, ctx.sliceContext, ctx.ftsWriter, ctx.globalFTSBudget)
        let (overview, header) = (context.overview, context.overview.header)
        var swiftTypesCount = 0
        var swiftConformancesCount = 0
        var swiftAssociatedTypesCount = 0
        var hasSwiftFiles = false

        if !header.isEncrypted && !overview.selectedSlice.isByteSwapped {
            try Task.checkCancellation()
            do {
                let swiftResult = try LCMachOSwiftParser.parseMetadata(
                    context: context,
                    rootURL: rootURL,
                    needsSecurityScope: needsSecurityScope
                )
                targetDiagnostics.append(contentsOf: swiftResult.diagnostics)
                swiftTypesCount = swiftResult.types.count
                swiftConformancesCount = swiftResult.conformances.count
                swiftAssociatedTypesCount = swiftResult.associatedTypes.count

                let swiftDir = targetDir.appendingPathComponent("swift", isDirectory: true)
                try fm.createDirectory(at: swiftDir, withIntermediateDirectories: true)

                // Group conformances and associated types by conforming type name
                var conformancesByType: [String: [String]] = [:]
                for conf in swiftResult.conformances {
                    conformancesByType[conf.typeName, default: []].append(conf.protocolName)
                }
                var assocByType: [String: [LCSwiftAssociatedTypeInfo]] = [:]
                for assoc in swiftResult.associatedTypes {
                    assocByType[assoc.conformingTypeName, default: []].append(assoc)
                }

                // Stream conformances.jsonl & associated_types.jsonl
                if !swiftResult.conformances.isEmpty {
                    let confWriter = LCJSONLineWriter(url: swiftDir.appendingPathComponent("conformances.jsonl"))
                    for conf in swiftResult.conformances {
                        try Task.checkCancellation()
                        try confWriter.write(LCDumpStoredSwiftConformanceLine(
                            typeName: conf.typeName,
                            protocolName: conf.protocolName,
                            vmAddress: String(format: "0x%llX", conf.vmAddress)
                        ))
                    }
                    try confWriter.finish()
                }

                if !swiftResult.associatedTypes.isEmpty {
                    let assocWriter = LCJSONLineWriter(url: swiftDir.appendingPathComponent("associated_types.jsonl"))
                    for assoc in swiftResult.associatedTypes {
                        try Task.checkCancellation()
                        try assocWriter.write(LCDumpStoredSwiftAssociatedTypeLine(
                            conformingTypeName: assoc.conformingTypeName,
                            protocolName: assoc.protocolName,
                            mappings: assoc.mappings,
                            vmAddress: String(format: "0x%llX", assoc.vmAddress)
                        ))
                    }
                    try assocWriter.finish()
                }

                let writeIndividualSwiftFiles = (profile != .quickTriage)
                var swiftIndex: [LCDumpStoredSwiftIndexEntry] = []
                swiftIndex.reserveCapacity(swiftTypesCount)

                if writeIndividualSwiftFiles && !swiftResult.types.isEmpty {
                    let typesDir = swiftDir.appendingPathComponent("types", isDirectory: true)
                    try fm.createDirectory(at: typesDir, withIntermediateDirectories: true)

                    let summaryWriter = LCTextLineWriter(url: swiftDir.appendingPathComponent("SwiftSummary.swift"))
                    try summaryWriter.writeLine("//")
                    try summaryWriter.writeLine("//  SwiftSummary.swift")
                    try summaryWriter.writeLine("//  Generated by LiveContainer Binary Inspector for \(target.displayName)")
                    try summaryWriter.writeLine("//  Types: \(swiftTypesCount) | Conformances: \(swiftConformancesCount) | Associated Types: \(swiftAssociatedTypesCount)")
                    try summaryWriter.writeLine("//")
                    try summaryWriter.writeLine("")

                    var seenSwiftFiles = Set<String>()
                    for swiftType in swiftResult.types {
                        try Task.checkCancellation()
                        let protos = Array(Set(conformancesByType[swiftType.name] ?? [])).sorted()
                        let assocs = assocByType[swiftType.name] ?? []

                        let rendered = renderSwiftTypeDeclaration(
                            swiftType,
                            conformances: protos,
                            associatedTypes: assocs
                        )
                        let fileName = uniqueFilename(
                            stem: sanitizedFilename(swiftType.name),
                            ext: "swift",
                            seenLowercased: &seenSwiftFiles
                        )
                        try rendered.write(
                            to: typesDir.appendingPathComponent(fileName),
                            atomically: true,
                            encoding: .utf8
                        )
                        try summaryWriter.writeLine(rendered)
                        try summaryWriter.writeLine("")

                        let dumpRel = "targets/\(slug)/swift/types/\(fileName)"
                        let confPart = protos.isEmpty ? "" : " · \(protos.count) conformances"
                        let subtitle = "\(swiftType.kind.rawValue) · \(swiftType.fields.count) fields\(confPart)"
                        swiftIndex.append(LCDumpStoredSwiftIndexEntry(
                            name: swiftType.name,
                            kind: swiftType.kind.rawValue,
                            subtitle: subtitle,
                            vmAddress: String(format: "0x%llX", swiftType.vmAddress),
                            fieldCount: swiftType.fields.count,
                            conformances: protos,
                            relativePath: dumpRel
                        ))

                        let bodyParts = [
                            "\(swiftType.kind.rawValue) \(swiftType.name)",
                            protos.isEmpty ? "" : "conforms: \(protos.joined(separator: ", "))",
                            swiftType.fields.prefix(40).map { "\($0.name): \($0.typeName)" }.joined(separator: "; ")
                        ].filter { !$0.isEmpty }.joined(separator: " | ")

                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .swift,
                            title: swiftType.name,
                            body: String(bodyParts.prefix(2_000)),
                            relativeFilePath: dumpRel
                        )
                    }

                    try summaryWriter.finish()
                    hasSwiftFiles = true
                } else {
                    let indexRel = "targets/\(slug)/swift/_index.json"
                    for swiftType in swiftResult.types {
                        try Task.checkCancellation()
                        let protos = Array(Set(conformancesByType[swiftType.name] ?? [])).sorted()
                        let confPart = protos.isEmpty ? "" : " · \(protos.count) conformances"
                        let subtitle = "\(swiftType.kind.rawValue) · \(swiftType.fields.count) fields\(confPart)"
                        swiftIndex.append(LCDumpStoredSwiftIndexEntry(
                            name: swiftType.name,
                            kind: swiftType.kind.rawValue,
                            subtitle: subtitle,
                            vmAddress: String(format: "0x%llX", swiftType.vmAddress),
                            fieldCount: swiftType.fields.count,
                            conformances: protos,
                            relativePath: nil
                        ))

                        let bodyParts = [
                            "\(swiftType.kind.rawValue) \(swiftType.name)",
                            protos.isEmpty ? "" : "conforms: \(protos.joined(separator: ", "))",
                            swiftType.fields.prefix(32).map { "\($0.name): \($0.typeName)" }.joined(separator: "; ")
                        ].filter { !$0.isEmpty }.joined(separator: " | ")

                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .swift,
                            title: swiftType.name,
                            body: String(bodyParts.prefix(2_000)),
                            relativeFilePath: indexRel
                        )
                    }
                }

                // Index standalone conformances & associated types not already obvious
                let confRel = "targets/\(slug)/swift/conformances.jsonl"
                for conf in swiftResult.conformances.prefix(10_000) {
                    if ftsWriter.insertedCount >= globalFTSBudget { break }
                    try ftsWriter.insert(
                        targetSlug: slug,
                        scope: .swift,
                        title: "\(conf.typeName): \(conf.protocolName)",
                        body: "conformance \(conf.typeName) : \(conf.protocolName) @ \(String(format: "0x%llX", conf.vmAddress))",
                        relativeFilePath: confRel
                    )
                }

                let assocRel = "targets/\(slug)/swift/associated_types.jsonl"
                for assoc in swiftResult.associatedTypes.prefix(5_000) {
                    if ftsWriter.insertedCount >= globalFTSBudget { break }
                    let mappingStr = assoc.mappings.sorted { $0.key < $1.key }
                        .map { "\($0.key)=\($0.value)" }
                        .joined(separator: ", ")
                    try ftsWriter.insert(
                        targetSlug: slug,
                        scope: .swift,
                        title: "\(assoc.conformingTypeName) (\(assoc.protocolName))",
                        body: "associatedtype \(mappingStr)",
                        relativeFilePath: assocRel
                    )
                }

                try writeJSON(swiftIndex, to: swiftDir.appendingPathComponent("_index.json"))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                targetDiagnostics.append("Swift metadata skipped: \(error.localizedDescription)")
            }
        }
        return (swiftTypesCount, swiftConformancesCount, swiftAssociatedTypesCount, hasSwiftFiles)
    }

    nonisolated static func extractTargetSymbols(
        _ ctx: TargetExtractionContext,
        diagnostics targetDiagnostics: inout [String]
    ) throws -> (exports: Int, symtab: Int) {
        let (slug, isPrimaryTarget, profile, rootURL, needsSecurityScope, targetDir, context, ftsWriter, globalFTSBudget) =
            (ctx.slug, ctx.isPrimaryTarget, ctx.profile, ctx.rootURL, ctx.needsSecurityScope, ctx.targetDir, ctx.sliceContext, ctx.ftsWriter, ctx.globalFTSBudget)
        var exportsCount = 0
        var symtabCount = 0
        if profile != .quickTriage {
            try Task.checkCancellation()
            do {
                let symbolsResult = try LCMachOSymbolsParser.parseSymbols(
                    context: context,
                    rootURL: rootURL,
                    needsSecurityScope: needsSecurityScope
                )
                targetDiagnostics.append(contentsOf: symbolsResult.diagnostics)

                let symbolsDir = targetDir.appendingPathComponent("symbols", isDirectory: true)
                let exportsWriter = LCJSONLineWriter(url: symbolsDir.appendingPathComponent("exports.jsonl"))
                let symtabWriter = LCJSONLineWriter(url: symbolsDir.appendingPathComponent("symtab.jsonl"))

                let exportsRel = "targets/\(slug)/symbols/exports.jsonl"
                let symtabRel = "targets/\(slug)/symbols/symtab.jsonl"
                let symtabFTSLimit = isPrimaryTarget ? 80_000 : 8_000
                var symtabFTSIndexed = 0

                for sym in symbolsResult.symbols {
                    try Task.checkCancellation()
                    let addrHex = String(format: "0x%llX", sym.address)
                    let row = LCDumpStoredSymbolLine(
                        rawName: sym.rawName,
                        demangledName: sym.demangledName,
                        address: addrHex,
                        scope: sym.scope.rawValue,
                        isSwift: sym.isSwift,
                        isObjC: sym.isObjC
                    )

                    if sym.scope == .exported {
                        try exportsWriter.write(row)
                        exportsCount += 1
                        if ftsWriter.insertedCount < globalFTSBudget {
                            try ftsWriter.insert(
                                targetSlug: slug,
                                scope: .symbols,
                                title: String(sym.demangledName.prefix(240)),
                                body: "\(sym.scope.rawValue) \(addrHex) \(sym.rawName)",
                                relativeFilePath: exportsRel
                            )
                        }
                    } else {
                        try symtabWriter.write(row)
                        symtabCount += 1
                        if symtabFTSIndexed < symtabFTSLimit && ftsWriter.insertedCount < globalFTSBudget {
                            try ftsWriter.insert(
                                targetSlug: slug,
                                scope: .symbols,
                                title: String(sym.demangledName.prefix(240)),
                                body: "\(sym.scope.rawValue) \(addrHex) \(sym.rawName)",
                                relativeFilePath: symtabRel
                            )
                            symtabFTSIndexed += 1
                        }
                    }
                }

                try exportsWriter.finish()
                try symtabWriter.finish()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                targetDiagnostics.append("Symbols extraction skipped: \(error.localizedDescription)")
            }
        }
        return (exportsCount, symtabCount)
    }

    nonisolated static func extractTargetStrings(
        _ ctx: TargetExtractionContext,
        diagnostics targetDiagnostics: inout [String]
    ) throws -> Int {
        let (slug, isPrimaryTarget, profile, rootURL, needsSecurityScope, targetDir, context, ftsWriter, globalFTSBudget) =
            (ctx.slug, ctx.isPrimaryTarget, ctx.profile, ctx.rootURL, ctx.needsSecurityScope, ctx.targetDir, ctx.sliceContext, ctx.ftsWriter, ctx.globalFTSBudget)
        let header = context.overview.header
        var stringsCount = 0
        if profile != .quickTriage && !header.isEncrypted {
            try Task.checkCancellation()
            do {
                let stringsResult = try LCMachOStringsParser.extractStrings(
                    context: context,
                    rootURL: rootURL,
                    needsSecurityScope: needsSecurityScope,
                    maxSectionBytes: 8 * 1024 * 1024,
                    maxStrings: 100_000,
                    includeCFStrings: true
                )
                targetDiagnostics.append(contentsOf: stringsResult.diagnostics)
                stringsCount = stringsResult.entries.count

                let stringsDir = targetDir.appendingPathComponent("strings", isDirectory: true)
                let urlsWriter = LCTextLineWriter(url: stringsDir.appendingPathComponent("urls.txt"))
                let schemesWriter = LCTextLineWriter(url: stringsDir.appendingPathComponent("schemes.txt"))
                let pathsWriter = LCTextLineWriter(url: stringsDir.appendingPathComponent("paths.txt"))
                let identifiersWriter = LCTextLineWriter(url: stringsDir.appendingPathComponent("identifiers.txt"))
                let allWriter = LCJSONLineWriter(url: stringsDir.appendingPathComponent("all.jsonl"))

                let generalFTSLimit = isPrimaryTarget ? 50_000 : 5_000
                var generalFTSIndexed = 0

                for entry in stringsResult.entries {
                    try Task.checkCancellation()
                    let addrHex = String(format: "0x%llX", entry.vmAddress)
                    let row = LCDumpStoredStringLine(
                        value: entry.value,
                        category: entry.category.rawValue,
                        section: entry.sectionName,
                        vmAddress: addrHex,
                        fileOffset: entry.fileOffset
                    )
                    try allWriter.write(row)

                    let singleLineValue = entry.value
                        .replacingOccurrences(of: "\r\n", with: "\\n")
                        .replacingOccurrences(of: "\n", with: "\\n")
                        .replacingOccurrences(of: "\r", with: "\\r")

                    let ftsRel: String
                    let shouldIndexInFTS: Bool
                    switch entry.category {
                    case .url:
                        try urlsWriter.writeLine(singleLineValue)
                        ftsRel = "targets/\(slug)/strings/urls.txt"
                        shouldIndexInFTS = ftsWriter.insertedCount < globalFTSBudget
                    case .urlScheme:
                        try schemesWriter.writeLine(singleLineValue)
                        ftsRel = "targets/\(slug)/strings/schemes.txt"
                        shouldIndexInFTS = ftsWriter.insertedCount < globalFTSBudget
                    case .path:
                        try pathsWriter.writeLine(singleLineValue)
                        ftsRel = "targets/\(slug)/strings/paths.txt"
                        shouldIndexInFTS = ftsWriter.insertedCount < globalFTSBudget
                    case .identifier:
                        try identifiersWriter.writeLine(singleLineValue)
                        ftsRel = "targets/\(slug)/strings/identifiers.txt"
                        shouldIndexInFTS = ftsWriter.insertedCount < globalFTSBudget
                    case .general, .all:
                        ftsRel = "targets/\(slug)/strings/all.jsonl"
                        if generalFTSIndexed < generalFTSLimit && ftsWriter.insertedCount < globalFTSBudget {
                            shouldIndexInFTS = true
                            generalFTSIndexed += 1
                        } else {
                            shouldIndexInFTS = false
                        }
                    }

                    if shouldIndexInFTS {
                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .strings,
                            title: String(singleLineValue.prefix(240)),
                            body: "\(entry.category.rawValue) \(entry.sectionName) \(addrHex) \(singleLineValue)",
                            relativeFilePath: ftsRel
                        )
                    }
                }

                try urlsWriter.finish()
                try schemesWriter.finish()
                try pathsWriter.finish()
                try identifiersWriter.finish()
                try allWriter.finish()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                targetDiagnostics.append("Strings extraction skipped: \(error.localizedDescription)")
            }
        }
        return stringsCount
    }
}
