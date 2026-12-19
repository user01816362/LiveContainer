//
//  LCAgentARM64RETools.swift
//  LiveContainerSwiftUI
//
//  Agent reverse-engineering tools built on LiveContainer's native Mach-O
//  parser, pure-Swift ARM64 disassembler, pure-Swift ARM64 assembler, and
//  streaming static cross-reference scanner.
//

import Foundation

enum LCAgentARM64RETools {
    private static let maxOutputChars = 28_000
    private static let defaultMaxDisasmInstructions = 200
    private static let hardMaxDisasmInstructions = 1024
    private static let defaultMaxXrefHits = 50
    private static let hardMaxXrefHits = 200
    private static let defaultAssemblePC: UInt64 = 0x1_0000_0000

    // MARK: - Tool Definitions

    static var toolDefinitions: [LCAgentToolDefinition] {
        [
            LCAgentToolDefinition(
                name: "binary_disassemble_function",
                description: "Disassemble an ARM64/ARM64e function or address range from an installed LiveContainer app or allowed local Mach-O/.app/.ipa/.dylib path, with automatic LC_FUNCTION_STARTS bounds, symbol/ObjC IMP resolution, ADRP+ADD/LDR string & selector annotations, and stub call labels.",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Bundle identifier or folder name of an installed LiveContainer app."),
                        "name": prop("string", "Display name of an installed LiveContainer app (used if bundle_id is omitted)."),
                        "source_path": prop("string", "Allowed local path to an .app, .ipa, .tipa, .dylib, or Mach-O inside Documents/, Modules/, StudioProjects/, AppGroup/, or tmp/."),
                        "binary_relative_path": prop("string", "Optional relative path inside an .app bundle (e.g. 'Frameworks/Foo.framework/Foo'); defaults to the main executable."),
                        "vmaddr": prop("string", "Virtual address in hex (e.g. '0x100004000') or integer to disassemble (expands to enclosing function if present in LC_FUNCTION_STARTS)."),
                        "symbol": prop("string", "Symbol name (raw or demangled C/Swift/ObjC name, exact or substring) to resolve and disassemble."),
                        "objc_selector": prop("string", "Objective-C method/selector to locate and disassemble (e.g. '-[MyClass foo:]', '+[MyClass shared]', or 'foo:')."),
                        "max_instructions": prop("integer", "Maximum number of ARM64 instructions to return (default 200, max 1024)."),
                        "arch": prop("string", "Optional architecture slice preference for FAT binaries (e.g. 'arm64', 'arm64e').")
                    ],
                    required: []
                )
            ),
            LCAgentToolDefinition(
                name: "binary_find_xrefs",
                description: "Find static ARM64 cross-references in __TEXT,__text to a string literal (__cstring/__cfstring), Objective-C selector (__objc_selrefs/IMP), symbol/class/import (__got/__la_symbol_ptr/__stubs), or explicit VM address. Returns each caller instruction, enclosing function name/address, and 3 lines of surrounding disassembly context.",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Bundle identifier or folder name of an installed LiveContainer app."),
                        "name": prop("string", "Display name of an installed LiveContainer app (used if bundle_id is omitted)."),
                        "source_path": prop("string", "Allowed local path to an .app, .ipa, .tipa, .dylib, or Mach-O inside Documents/, Modules/, StudioProjects/, AppGroup/, or tmp/."),
                        "binary_relative_path": prop("string", "Optional relative path inside an .app bundle; defaults to the main executable."),
                        "query_string": prop("string", "String literal (exact or case-insensitive substring) to find in __cstring/__cfstring and cross-reference."),
                        "objc_selector": prop("string", "Objective-C selector or method (e.g. 'isPremium', '-[MyClass foo:]') to cross-reference via __objc_selrefs and/or IMP."),
                        "symbol": prop("string", "Symbol, class, or imported function name (e.g. '_objc_msgSend', 'MyClass', 'checkLicense') to cross-reference."),
                        "target_vmaddr": prop("string", "Explicit target VM address in hex (e.g. '0x100123456') or integer to cross-reference."),
                        "max_hits": prop("integer", "Maximum number of cross-reference hits to return (default 50, max 200)."),
                        "arch": prop("string", "Optional architecture slice preference for FAT binaries (e.g. 'arm64', 'arm64e').")
                    ],
                    required: []
                )
            ),
            LCAgentToolDefinition(
                name: "binary_assemble_arm64",
                description: "Assemble one or more ARM64 instructions (pure Swift, zero external deps) at a specified PC virtual address into little-endian patch_hex bytes, per-instruction 32-bit words, and round-trip verified disassembly. Supports ';' or newline separators, '//' comments, branches/adr/adrp PC-relative resolution, moves, ALU, and loads/stores.",
                inputSchema: schema(
                    properties: [
                        "asm": prop("string", "ARM64 assembly source separated by ';' or newlines (e.g. 'mov x0, #1; ret')."),
                        "pc": prop("string", "Optional starting virtual address (hex e.g. '0x100004000' or integer, default '0x100000000') used for PC-relative branches/adr/adrp.")
                    ],
                    required: ["asm"]
                )
            )
        ]
    }

    // MARK: - Execution Entry Point

    static func execute(
        toolCall: LCAgentToolCall,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> LCAgentToolExecutionOutcome? {
        let args = toolCall.decodedArguments() ?? [:]
        switch toolCall.name {
        case "binary_disassemble_function":
            return await executeDisassembleFunction(args: args, progressHandler: progressHandler)
        case "binary_find_xrefs":
            return await executeFindXrefs(args: args, progressHandler: progressHandler)
        case "binary_assemble_arm64":
            return executeAssembleARM64(args: args)
        default:
            return nil
        }
    }

    // MARK: - Tool 1: binary_disassemble_function

    private static func executeDisassembleFunction(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        do {
            let vmaddrArg = args["vmaddr"]
            let symbolQuery = args["symbol"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let objcQuery = args["objc_selector"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let archPref = args["arch"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            let parsedVMAddr: UInt64?
            if let vmaddrArg, !isNullOrEmpty(vmaddrArg) {
                parsedVMAddr = try LCAgentBinaryPatchTools.parseFlexibleAddress(vmaddrArg, fieldName: "vmaddr", defaultHex: true)
            } else {
                parsedVMAddr = nil
            }

            guard parsedVMAddr != nil || !symbolQuery.isEmpty || !objcQuery.isEmpty else {
                return LCAgentToolExecutionOutcome(
                    content: "Provide at least one target: 'vmaddr', 'symbol', or 'objc_selector'.",
                    isError: true
                )
            }

            let maxInstructions = min(
                max(1, args["max_instructions"]?.intValue ?? defaultMaxDisasmInstructions),
                hardMaxDisasmInstructions
            )

            let target = try await LCAgentBinaryPatchTools.resolveInspectableBinaryTarget(
                args: args,
                progressHandler: progressHandler
            )
            defer { target.cleanup() }

            await emitProgress(progressHandler, stage: "Disassembling", detail: "Parsing Mach-O & symbols for \(target.binaryURL.lastPathComponent)…")

            let report = try await lcRunOffMain { () throws -> String in
                let context = try parsePreferredSliceContext(at: target.binaryURL, archPreference: archPref)
                if context.overview.header.isEncrypted {
                    throw LCMachOInspectorError.encryptedBinaryCannotDump
                }

                let functionStarts = (try? LCMachOFunctionStartsParser.extractFunctionStarts(
                    context: context,
                    rootURL: target.binaryURL,
                    needsSecurityScope: false
                )) ?? []

                let symbolsResult = (try? LCMachOSymbolsParser.parseSymbols(
                    context: context,
                    rootURL: target.binaryURL,
                    needsSecurityScope: false
                ))

                let objcResult: LCObjCDumpResult? = context.overview.header.hasObjCMetadata
                    ? (try? LCMachOObjCDumper.dumpMetadata(
                        context: context,
                        rootURL: target.binaryURL,
                        needsSecurityScope: false,
                        maxClasses: 15_000,
                        maxProtocols: 2_000,
                        maxCategories: 5_000
                    ))
                    : nil

                let stringsResult = (try? LCMachOStringsParser.extractStrings(
                    context: context,
                    rootURL: target.binaryURL,
                    needsSecurityScope: false,
                    maxSectionBytes: 2 * 1024 * 1024,
                    maxStrings: 25_000,
                    includeCFStrings: true
                ))

                let symbolMap = buildSymbolMap(
                    context: context,
                    symbolsResult: symbolsResult,
                    objcResult: objcResult
                )
                let stringMap = buildStringMap(stringsResult: stringsResult)

                // Resolve target VM address
                var targetAddress: UInt64? = parsedVMAddr
                var resolvedLabel: String? = nil
                var alternativeMatches: [String] = []

                if targetAddress == nil && !objcQuery.isEmpty {
                    let matches = findObjCMethodMatches(query: objcQuery, in: objcResult)
                    guard let best = matches.first else {
                        throw LCBinaryPatchError.fileNotFound("No Objective-C method matched '\(objcQuery)' in \(target.binaryURL.lastPathComponent).")
                    }
                    targetAddress = best.imp
                    resolvedLabel = best.fullName
                    if matches.count > 1 {
                        alternativeMatches = matches.dropFirst().prefix(10).map {
                            "\($0.fullName) @ \(hex64($0.imp))"
                        }
                    }
                }

                if targetAddress == nil && !symbolQuery.isEmpty {
                    let symMatches = findSymbolMatches(
                        query: symbolQuery,
                        symbolsResult: symbolsResult,
                        objcResult: objcResult
                    )
                    guard let best = symMatches.first else {
                        throw LCBinaryPatchError.fileNotFound("No symbol or ObjC method matched '\(symbolQuery)' in \(target.binaryURL.lastPathComponent).")
                    }
                    targetAddress = best.address
                    resolvedLabel = best.name
                    if symMatches.count > 1 {
                        alternativeMatches = symMatches.dropFirst().prefix(10).map {
                            "\($0.name) @ \(hex64($0.address))"
                        }
                    }
                }

                guard let finalAddr = targetAddress else {
                    throw LCBinaryPatchError.invalidArgument("Unable to resolve target disassembly address.")
                }

                let disasm = try LCARM64Disassembler.disassembleFunction(
                    context: context,
                    rootURL: target.binaryURL,
                    needsSecurityScope: false,
                    targetAddress: finalAddr,
                    functionStarts: functionStarts,
                    symbolMap: symbolMap,
                    stringMap: stringMap,
                    maxInstructions: maxInstructions
                )

                var lines: [String] = []
                lines.append("ARM64 Disassembly: \(target.displayLabel)")
                lines.append("- Binary: \(target.binaryURL.lastPathComponent) (\(context.overview.selectedSlice.architectureName))")
                if let uuid = context.overview.header.uuid {
                    lines.append("- LC_UUID: \(uuid)")
                }
                let displayFn = disasm.functionName ?? resolvedLabel ?? "sub_\(String(format: "%llx", disasm.startAddress))"
                lines.append("- Function: \(displayFn)")
                lines.append("- Range: \(hex64(disasm.startAddress)) ..< \(hex64(disasm.endAddress)) (\(disasm.instructions.count) instruction(s)\(disasm.truncated ? ", truncated at max_instructions=\(maxInstructions)" : ""))")
                if finalAddr != disasm.startAddress {
                    lines.append("- Requested Address: \(hex64(finalAddr))")
                }

                if !alternativeMatches.isEmpty {
                    lines.append("- Other Matches (pass vmaddr to inspect):")
                    for alt in alternativeMatches {
                        lines.append("    \(alt)")
                    }
                }

                lines.append("")
                if disasm.instructions.isEmpty {
                    lines.append("(no readable instructions at \(hex64(finalAddr)))")
                } else {
                    for insn in disasm.instructions {
                        let marker = (insn.address == (finalAddr & ~UInt64(0x3)) && finalAddr != disasm.startAddress) ? ">>> " : "    "
                        lines.append("\(marker)\(insn.formattedLine)")
                    }
                }

                return lines.joined(separator: "\n")
            }

            return LCAgentToolExecutionOutcome(content: truncateOutput(report))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    // MARK: - Tool 2: binary_find_xrefs

    private static func executeFindXrefs(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        do {
            let queryString = args["query_string"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let objcSelector = args["objc_selector"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let symbolQuery = args["symbol"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let archPref = args["arch"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            let explicitTargetVM: UInt64?
            if let rawVM = args["target_vmaddr"], !isNullOrEmpty(rawVM) {
                explicitTargetVM = try LCAgentBinaryPatchTools.parseFlexibleAddress(rawVM, fieldName: "target_vmaddr", defaultHex: true)
            } else {
                explicitTargetVM = nil
            }

            guard !queryString.isEmpty || !objcSelector.isEmpty || !symbolQuery.isEmpty || explicitTargetVM != nil else {
                return LCAgentToolExecutionOutcome(
                    content: "Provide at least one target to cross-reference: 'query_string', 'objc_selector', 'symbol', or 'target_vmaddr'.",
                    isError: true
                )
            }

            let maxHits = min(
                max(1, args["max_hits"]?.intValue ?? defaultMaxXrefHits),
                hardMaxXrefHits
            )

            let target = try await LCAgentBinaryPatchTools.resolveInspectableBinaryTarget(
                args: args,
                progressHandler: progressHandler
            )
            defer { target.cleanup() }

            await emitProgress(progressHandler, stage: "Scanning Xrefs", detail: "Resolving targets & scanning __TEXT,__text in \(target.binaryURL.lastPathComponent)…")

            let report = try await lcRunOffMain { () throws -> String in
                let context = try parsePreferredSliceContext(at: target.binaryURL, archPreference: archPref)
                if context.overview.header.isEncrypted {
                    throw LCMachOInspectorError.encryptedBinaryCannotDump
                }

                let reader = try LCBoundedFileReader(url: target.binaryURL)
                let functionStarts = (try? LCMachOFunctionStartsParser.extractFunctionStarts(
                    context: context,
                    rootURL: target.binaryURL,
                    needsSecurityScope: false
                )) ?? []

                let symbolsResult = (try? LCMachOSymbolsParser.parseSymbols(
                    context: context,
                    rootURL: target.binaryURL,
                    needsSecurityScope: false
                ))

                let objcResult: LCObjCDumpResult? = context.overview.header.hasObjCMetadata
                    ? (try? LCMachOObjCDumper.dumpMetadata(
                        context: context,
                        rootURL: target.binaryURL,
                        needsSecurityScope: false,
                        maxClasses: 15_000,
                        maxProtocols: 2_000,
                        maxCategories: 5_000
                    ))
                    : nil

                let stringsResult = (try? LCMachOStringsParser.extractStrings(
                    context: context,
                    rootURL: target.binaryURL,
                    needsSecurityScope: false,
                    maxSectionBytes: 4 * 1024 * 1024,
                    maxStrings: 40_000,
                    includeCFStrings: true
                ))

                let symbolMap = buildSymbolMap(
                    context: context,
                    symbolsResult: symbolsResult,
                    objcResult: objcResult
                )
                let stringMap = buildStringMap(stringsResult: stringsResult)

                var targetAddresses = Set<UInt64>()
                var targetLabels: [UInt64: String] = [:]

                // A. Explicit VM address
                if let vm = explicitTargetVM {
                    targetAddresses.insert(vm)
                    targetLabels[vm] = symbolMap[vm] ?? stringMap[vm] ?? hex64(vm)
                }

                // B. String query (__cstring / __cfstring)
                if !queryString.isEmpty {
                    let matchedStrings = findMatchingStrings(query: queryString, in: stringsResult, limit: 32)
                    for entry in matchedStrings {
                        targetAddresses.insert(entry.vmAddress)
                        targetLabels[entry.vmAddress] = "\"\(entry.value.prefix(64))\""
                    }
                    // Also scan __cstring directly if stringsResult was truncated or string < 4 chars
                    if targetAddresses.isEmpty {
                        let directHits = scanCStringSectionMatches(
                            query: queryString,
                            reader: reader,
                            vmMap: context.vmMap,
                            sectionNames: ["__cstring"],
                            limit: 32
                        )
                        for hit in directHits {
                            targetAddresses.insert(hit.vmAddress)
                            targetLabels[hit.vmAddress] = "\"\(hit.value.prefix(64))\""
                        }
                    }
                }

                // C. Objective-C selector / method query
                if !objcSelector.isEmpty {
                    // Check ObjC method IMPs first
                    let methodMatches = findObjCMethodMatches(query: objcSelector, in: objcResult)
                    for m in methodMatches.prefix(24) {
                        targetAddresses.insert(m.imp)
                        targetLabels[m.imp] = m.fullName
                    }

                    // Extract pure selector part (strip "-[Class " and "]") to find __objc_methname / __objc_selrefs
                    let pureSel = extractPureSelector(from: objcSelector)
                    let methHits = scanCStringSectionMatches(
                        query: pureSel,
                        reader: reader,
                        vmMap: context.vmMap,
                        sectionNames: ["__objc_methname"],
                        limit: 24
                    )
                    for hit in methHits {
                        targetAddresses.insert(hit.vmAddress)
                        targetLabels[hit.vmAddress] = "@selector(\(hit.value))"
                    }
                }

                // D. Symbol / Class / Imported Bind query
                if !symbolQuery.isEmpty {
                    let symMatches = findSymbolMatches(
                        query: symbolQuery,
                        symbolsResult: symbolsResult,
                        objcResult: objcResult
                    )
                    for m in symMatches.prefix(24) {
                        targetAddresses.insert(m.address)
                        targetLabels[m.address] = m.name
                    }
                    // Match ObjC class addresses
                    if let objc = objcResult {
                        for cls in objc.classes where cls.name.localizedCaseInsensitiveContains(symbolQuery) {
                            targetAddresses.insert(cls.vmAddress)
                            targetLabels[cls.vmAddress] = "class \(cls.name)"
                            if targetAddresses.count >= 48 { break }
                        }
                    }
                    // Match chained-fixup imported bindings in __got / __la_symbol_ptr / __objc_classrefs
                    let bindSlots = findBoundPointerSlots(
                        query: symbolQuery,
                        reader: reader,
                        vmMap: context.vmMap,
                        fixups: context.chainedFixups,
                        limit: 24
                    )
                    for slot in bindSlots {
                        targetAddresses.insert(slot.slotVM)
                        targetLabels[slot.slotVM] = slot.symbolName
                    }
                }

                var lines: [String] = []
                lines.append("Static ARM64 Cross-References: \(target.displayLabel)")
                lines.append("- Binary: \(target.binaryURL.lastPathComponent) (\(context.overview.selectedSlice.architectureName))")

                guard !targetAddresses.isEmpty else {
                    lines.append("- Resolved Targets: 0 (no matching string, selector, symbol, or import found)")
                    return lines.joined(separator: "\n")
                }

                let sortedTargets = targetAddresses.sorted()
                lines.append("- Resolved Targets (\(sortedTargets.count)):")
                for addr in sortedTargets.prefix(12) {
                    let lbl = targetLabels[addr] ?? hex64(addr)
                    lines.append("    \(hex64(addr)) -> \(lbl)")
                }
                if sortedTargets.count > 12 {
                    lines.append("    … (\(sortedTargets.count - 12) more target address(es))")
                }

                let hits = try LCMachOXrefScanner.scanXrefs(
                    context: context,
                    rootURL: target.binaryURL,
                    needsSecurityScope: false,
                    targetAddresses: targetAddresses,
                    targetLabels: targetLabels,
                    functionStarts: functionStarts,
                    symbolMap: symbolMap,
                    maxHits: maxHits
                )

                lines.append("- Xref Hits: \(hits.count)\(hits.count >= maxHits ? " (capped at max_hits=\(maxHits))" : "")")
                lines.append("")

                if hits.isEmpty {
                    lines.append("(no direct or ADRP/stub cross-references found in __TEXT,__text)")
                } else {
                    for (idx, hit) in hits.enumerated() {
                        let fnDesc: String
                        if let fnName = hit.fromFunctionName, let fnAddr = hit.fromFunctionAddress {
                            fnDesc = "\(fnName) (\(hex64(fnAddr)) + \(String(format: "0x%llx", hit.fromAddress &- fnAddr)))"
                        } else if let fnAddr = hit.fromFunctionAddress {
                            fnDesc = "sub_\(String(format: "%llx", fnAddr)) (+\(String(format: "0x%llx", hit.fromAddress &- fnAddr)))"
                        } else {
                            fnDesc = "(unknown function)"
                        }
                        let targetDesc = hit.targetLabel.map { "\($0) (\(hex64(hit.targetAddress)))" } ?? hex64(hit.targetAddress)
                        lines.append("\(idx + 1). \(hex64(hit.fromAddress)) [\(hit.kind)] in \(fnDesc) -> \(targetDesc)")

                        // 3 lines of surrounding disassembly context
                        let ctxStart = hit.fromAddress >= 4 ? (hit.fromAddress &- 4) : hit.fromAddress
                        if let ctx = try? LCARM64Disassembler.disassembleRange(
                            reader: reader,
                            vmMap: context.vmMap,
                            startAddress: ctxStart,
                            maxInstructions: 3,
                            symbolMap: symbolMap,
                            stringMap: stringMap
                        ) {
                            for insn in ctx.instructions {
                                let prefix = (insn.address == hit.fromAddress) ? "   >>> " : "       "
                                lines.append("\(prefix)\(insn.formattedLine)")
                            }
                        } else {
                            lines.append("   >>> \(hex64(hit.fromAddress)): \(hit.instructionText)")
                        }
                    }
                }

                return lines.joined(separator: "\n")
            }

            return LCAgentToolExecutionOutcome(content: truncateOutput(report))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    // MARK: - Tool 3: binary_assemble_arm64

    private static func executeAssembleARM64(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        do {
            guard let asm = args["asm"]?.stringValue,
                  !asm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return LCAgentToolExecutionOutcome(
                    content: "Missing required non-empty 'asm' string.",
                    isError: true
                )
            }

            let pc: UInt64
            if let pcArg = args["pc"], !isNullOrEmpty(pcArg) {
                pc = try LCAgentBinaryPatchTools.parseFlexibleAddress(pcArg, fieldName: "pc", defaultHex: true)
            } else {
                pc = defaultAssemblePC
            }

            let assembled = try LCARM64Assembler.assemble(asm, startAddress: pc)
            let bytes = try LCARM64Assembler.assembleToBytes(asm, startAddress: pc)
            let combinedHex = LCMachOBinaryEngine.formatHex([UInt8](bytes))

            var lines: [String] = []
            lines.append("ARM64 Assembly Verified (\(assembled.count) instruction(s), \(bytes.count) bytes)")
            lines.append("- Start PC: \(hex64(pc))")
            lines.append("- Patch Hex (little-endian): \(combinedHex)")
            lines.append("")
            lines.append("Instructions:")
            for insn in assembled {
                lines.append("  \(hex64(insn.address)): \(insn.hex)  (\(String(format: "0x%08x", insn.word)))  | \(insn.verifiedDisassembly)   // src: \(insn.source)")
            }

            return LCAgentToolExecutionOutcome(content: truncateOutput(lines.joined(separator: "\n")))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    // MARK: - Slice, Symbol, String & Indirection Helpers

    private static func parsePreferredSliceContext(
        at url: URL,
        archPreference: String
    ) throws -> LCMachOParsedSliceContext {
        if archPreference.isEmpty {
            return try LCMachOParser.parseSliceContext(at: url, needsSecurityScope: false)
        }
        let reader = try LCBoundedFileReader(url: url)
        let slices = try LCMachOParser.enumerateSlices(reader: reader)
        let wanted = archPreference.lowercased()
        if let matched = slices.first(where: { $0.architectureName.lowercased() == wanted }) {
            return try LCMachOParser.parseSliceContext(at: url, sliceIndex: matched.index, needsSecurityScope: false)
        }
        let available = slices.map(\.architectureName).joined(separator: ", ")
        throw LCBinaryPatchError.invalidArgument("Architecture '\(archPreference)' not found. Available slices: \(available).")
    }

    private static func buildSymbolMap(
        context: LCMachOParsedSliceContext,
        symbolsResult: LCMachOSymbolsResult?,
        objcResult: LCObjCDumpResult?
    ) -> [UInt64: String] {
        var map: [UInt64: String] = [:]

        if let symbols = symbolsResult?.symbols {
            map.reserveCapacity(symbols.count)
            for sym in symbols where sym.address != 0 {
                let display = sym.demangledName.isEmpty ? sym.rawName : sym.demangledName
                if map[sym.address] == nil || sym.scope == .exported {
                    map[sym.address] = display
                }
            }
        }

        if let objc = objcResult {
            for cls in objc.classes {
                if cls.vmAddress != 0 && map[cls.vmAddress] == nil {
                    map[cls.vmAddress] = "OBJC_CLASS_$_" + cls.name
                }
                for m in cls.instanceMethods where m.implementationAddress != 0 {
                    map[m.implementationAddress] = "-[\(cls.name) \(m.name)]"
                }
                for m in cls.classMethods where m.implementationAddress != 0 {
                    map[m.implementationAddress] = "+[\(cls.name) \(m.name)]"
                }
            }
            for cat in objc.categories {
                for m in cat.instanceMethods where m.implementationAddress != 0 {
                    map[m.implementationAddress] = "-[\(cat.className)(\(cat.name)) \(m.name)]"
                }
                for m in cat.classMethods where m.implementationAddress != 0 {
                    map[m.implementationAddress] = "+[\(cat.className)(\(cat.name)) \(m.name)]"
                }
            }
        }

        // Populate bound GOT / lazy-symbol-pointer slot names so stubs & ADRP+LDR calls resolve external imports
        if context.chainedFixups.hasChainedFixups,
           let reader = try? LCBoundedFileReader(url: context.overview.fileURL) {
            let bindSections: Set<String> = ["__got", "__auth_got", "__la_symbol_ptr", "__nl_symbol_ptr", "__auth_ptr"]
            for sec in context.vmMap.sections where bindSections.contains(sec.sectionName) {
                guard sec.size >= 8, sec.size <= 4 * 1024 * 1024, sec.fileOffset < context.vmMap.sliceSize else { continue }
                let avail = context.vmMap.sliceSize - sec.fileOffset
                let toRead = Int(min(sec.size, avail)) & ~0x7
                guard toRead >= 8,
                      let data = try? reader.readSliceData(
                          sliceOffset: context.vmMap.sliceOffset,
                          sliceSize: context.vmMap.sliceSize,
                          relativeOffset: sec.fileOffset,
                          count: toRead
                      ) else { continue }
                let count = data.count / 8
                for i in 0..<count {
                    guard let rawPtr = data.lcReadUInt64(at: i * 8), rawPtr != 0 else { continue }
                    let slotVM = sec.vmAddress &+ UInt64(i * 8)
                    if case let .bind(symName) = context.chainedFixups.resolvePointer(rawValue: rawPtr, atVMAddress: slotVM),
                       !symName.isEmpty {
                        map[slotVM] = LCDemangler.demangleIfNeeded(symName)
                    }
                }
            }
        }

        return map
    }

    private static func buildStringMap(stringsResult: LCMachOStringsResult?) -> [UInt64: String] {
        guard let entries = stringsResult?.entries else { return [:] }
        var map: [UInt64: String] = [:]
        map.reserveCapacity(entries.count)
        for entry in entries where entry.vmAddress != 0 {
            if map[entry.vmAddress] == nil {
                map[entry.vmAddress] = entry.value
            }
        }
        return map
    }

    private struct ResolvedObjCMethod {
        let fullName: String
        let selector: String
        let imp: UInt64
        let rank: Int
    }

    private static func findObjCMethodMatches(
        query: String,
        in objcResult: LCObjCDumpResult?
    ) -> [ResolvedObjCMethod] {
        guard let objc = objcResult else { return [] }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }

        var matches: [ResolvedObjCMethod] = []

        func consider(fullName: String, selector: String, imp: UInt64) {
            guard imp != 0 else { return }
            if fullName.caseInsensitiveCompare(q) == .orderedSame {
                matches.append(ResolvedObjCMethod(fullName: fullName, selector: selector, imp: imp, rank: 0))
            } else if selector.caseInsensitiveCompare(q) == .orderedSame {
                matches.append(ResolvedObjCMethod(fullName: fullName, selector: selector, imp: imp, rank: 1))
            } else if fullName.localizedCaseInsensitiveContains(q) || selector.localizedCaseInsensitiveContains(q) {
                matches.append(ResolvedObjCMethod(fullName: fullName, selector: selector, imp: imp, rank: 2))
            }
        }

        for cls in objc.classes {
            for m in cls.instanceMethods {
                consider(fullName: "-[\(cls.name) \(m.name)]", selector: m.name, imp: m.implementationAddress)
            }
            for m in cls.classMethods {
                consider(fullName: "+[\(cls.name) \(m.name)]", selector: m.name, imp: m.implementationAddress)
            }
        }
        for cat in objc.categories {
            for m in cat.instanceMethods {
                consider(fullName: "-[\(cat.className)(\(cat.name)) \(m.name)]", selector: m.name, imp: m.implementationAddress)
            }
            for m in cat.classMethods {
                consider(fullName: "+[\(cat.className)(\(cat.name)) \(m.name)]", selector: m.name, imp: m.implementationAddress)
            }
        }

        return matches.sorted { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.fullName.count < rhs.fullName.count
        }
    }

    private struct ResolvedSymbolMatch {
        let name: String
        let address: UInt64
        let rank: Int
    }

    private static func findSymbolMatches(
        query: String,
        symbolsResult: LCMachOSymbolsResult?,
        objcResult: LCObjCDumpResult?
    ) -> [ResolvedSymbolMatch] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let underscoredQ = q.hasPrefix("_") ? q : "_\(q)"

        var matches: [ResolvedSymbolMatch] = []
        var seenAddrs = Set<UInt64>()

        if let symbols = symbolsResult?.symbols {
            for sym in symbols where sym.address != 0 {
                let raw = sym.rawName
                let dem = sym.demangledName
                let display = dem.isEmpty ? raw : dem
                let rank: Int?
                if raw == q || raw == underscoredQ || dem == q {
                    rank = 0
                } else if raw.caseInsensitiveCompare(q) == .orderedSame
                            || raw.caseInsensitiveCompare(underscoredQ) == .orderedSame
                            || dem.caseInsensitiveCompare(q) == .orderedSame {
                    rank = 1
                } else if raw.localizedCaseInsensitiveContains(q) || dem.localizedCaseInsensitiveContains(q) {
                    rank = 2
                } else {
                    rank = nil
                }
                if let rank, seenAddrs.insert(sym.address).inserted {
                    matches.append(ResolvedSymbolMatch(name: display, address: sym.address, rank: rank))
                }
            }
        }

        // Also match ObjC method IMPs if queried via symbol
        let objcMatches = findObjCMethodMatches(query: q, in: objcResult)
        for m in objcMatches where seenAddrs.insert(m.imp).inserted {
            matches.append(ResolvedSymbolMatch(name: m.fullName, address: m.imp, rank: m.rank + 1))
        }

        return matches.sorted { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.name.count < rhs.name.count
        }
    }

    private static func findMatchingStrings(
        query: String,
        in stringsResult: LCMachOStringsResult?,
        limit: Int
    ) -> [LCMachOStringEntry] {
        guard let entries = stringsResult?.entries else { return [] }
        var exact: [LCMachOStringEntry] = []
        var partial: [LCMachOStringEntry] = []

        for entry in entries {
            if entry.value.caseInsensitiveCompare(query) == .orderedSame {
                exact.append(entry)
            } else if entry.value.localizedCaseInsensitiveContains(query) {
                partial.append(entry)
            }
        }
        return Array((exact + partial).prefix(limit))
    }

    private static func scanCStringSectionMatches(
        query: String,
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        sectionNames: [String],
        limit: Int
    ) -> [(vmAddress: UInt64, value: String)] {
        let nameSet = Set(sectionNames)
        var exact: [(UInt64, String)] = []
        var partial: [(UInt64, String)] = []

        for sec in vmMap.sections where nameSet.contains(sec.sectionName) {
            guard sec.size > 0, sec.fileOffset < vmMap.sliceSize else { continue }
            let avail = vmMap.sliceSize - sec.fileOffset
            let toRead = Int(min(sec.size, min(avail, 8 * 1024 * 1024)))
            guard toRead > 0,
                  let data = try? reader.readSliceData(
                      sliceOffset: vmMap.sliceOffset,
                      sliceSize: vmMap.sliceSize,
                      relativeOffset: sec.fileOffset,
                      count: toRead
                  ) else { continue }

            data.withUnsafeBytes { raw in
                guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                var start = 0
                let count = data.count
                while start < count {
                    var end = start
                    while end < count && bytes[end] != 0 { end += 1 }
                    let len = end - start
                    if len > 0 && len <= 512 {
                        let slice = Data(bytes: bytes.advanced(by: start), count: len)
                        if let str = String(data: slice, encoding: .utf8) {
                            let vm = sec.vmAddress &+ UInt64(start)
                            if str.caseInsensitiveCompare(query) == .orderedSame {
                                exact.append((vm, str))
                            } else if str.localizedCaseInsensitiveContains(query) && partial.count < limit {
                                partial.append((vm, str))
                            }
                        }
                    }
                    start = end + 1
                    if exact.count >= limit { break }
                }
            }
        }
        return Array((exact + partial).prefix(limit))
    }

    private static func findBoundPointerSlots(
        query: String,
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        fixups: LCMachOChainedFixupsDecoder,
        limit: Int
    ) -> [(slotVM: UInt64, symbolName: String)] {
        guard fixups.hasChainedFixups else { return [] }
        let tableNames: Set<String> = [
            "__got", "__auth_got", "__la_symbol_ptr", "__nl_symbol_ptr", "__auth_ptr", "__objc_classrefs"
        ]
        var exact: [(UInt64, String)] = []
        var partial: [(UInt64, String)] = []
        let underscored = query.hasPrefix("_") ? query : "_\(query)"

        for sec in vmMap.sections where tableNames.contains(sec.sectionName) {
            guard sec.size >= 8, sec.size <= 4 * 1024 * 1024, sec.fileOffset < vmMap.sliceSize else { continue }
            let avail = vmMap.sliceSize - sec.fileOffset
            let toRead = Int(min(sec.size, avail)) & ~0x7
            guard toRead >= 8,
                  let data = try? reader.readSliceData(
                      sliceOffset: vmMap.sliceOffset,
                      sliceSize: vmMap.sliceSize,
                      relativeOffset: sec.fileOffset,
                      count: toRead
                  ) else { continue }

            let count = data.count / 8
            for i in 0..<count {
                guard let rawPtr = data.lcReadUInt64(at: i * 8), rawPtr != 0 else { continue }
                let slotVM = sec.vmAddress &+ UInt64(i * 8)
                if case let .bind(sym) = fixups.resolvePointer(rawValue: rawPtr, atVMAddress: slotVM), !sym.isEmpty {
                    let dem = LCDemangler.demangleIfNeeded(sym)
                    if sym.caseInsensitiveCompare(query) == .orderedSame
                        || sym.caseInsensitiveCompare(underscored) == .orderedSame
                        || dem.caseInsensitiveCompare(query) == .orderedSame {
                        exact.append((slotVM, dem))
                    } else if (sym.localizedCaseInsensitiveContains(query) || dem.localizedCaseInsensitiveContains(query))
                                && partial.count < limit {
                        partial.append((slotVM, dem))
                    }
                }
            }
        }
        return Array((exact + partial).prefix(limit))
    }

    private static func extractPureSelector(from query: String) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if (trimmed.hasPrefix("-[") || trimmed.hasPrefix("+[")) && trimmed.hasSuffix("]") {
            let inner = trimmed.dropFirst(2).dropLast()
            if let spaceIdx = inner.firstIndex(of: " ") {
                let sel = String(inner[inner.index(after: spaceIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !sel.isEmpty { return sel }
            }
        }
        return trimmed
    }

    // MARK: - Formatting & Schema Helpers

    private static func emitProgress(
        _ handler: (@MainActor @Sendable (String, String) -> Void)?,
        stage: String,
        detail: String
    ) async {
        guard let handler else { return }
        await MainActor.run {
            handler(stage, detail)
        }
    }

    private static func isNullOrEmpty(_ value: LCJSONValue) -> Bool {
        switch value {
        case .null:
            return true
        case .string(let s):
            return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:
            return false
        }
    }

    private static func hex64(_ value: UInt64) -> String {
        String(format: "0x%llx", value)
    }

    private static func schema(
        properties: [String: LCJSONValue],
        required: [String]
    ) -> [String: LCJSONValue] {
        var dict: [String: LCJSONValue] = [
            "type": .string("object"),
            "properties": .object(properties)
        ]
        if !required.isEmpty {
            dict["required"] = .array(required.map { .string($0) })
        }
        return dict
    }

    private static func prop(_ type: String, _ description: String) -> LCJSONValue {
        .object([
            "type": .string(type),
            "description": .string(description)
        ])
    }

    private static func truncateOutput(_ text: String, limit: Int = maxOutputChars) -> String {
        guard text.count > limit else { return text }
        let kept = String(text.prefix(limit))
        return "\(kept)\n… [truncated \(text.count - limit) chars]"
    }
}
