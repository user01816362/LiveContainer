//
//  LCMachOXrefScanner.swift
//  LiveContainerSwiftUI
//
//  High-speed streaming static ARM64 cross-reference scanner over Mach-O
//  `__TEXT,__text`. Tracks per-register `ADRP` pages, resolves Mach-O data
//  indirection (`__cfstring`, `__objc_selrefs`, `__objc_classrefs`, `__got`,
//  `__la_symbol_ptr`, `__stubs`), and attributes hits via binary search over
//  `LC_FUNCTION_STARTS` and symbol tables.
//

import Foundation

/// A single static cross-reference from an ARM64 instruction to a target VM address.
struct LCMachOXrefHit: Identifiable, Hashable, Sendable {
    let id: String
    let fromAddress: UInt64
    let fromFunctionAddress: UInt64?
    let fromFunctionName: String?
    let targetAddress: UInt64
    let targetLabel: String?
    let kind: String
    let instructionText: String
}

/// Streaming single-pass static ARM64 cross-reference scanner.
enum LCMachOXrefScanner {
    private static let chunkBytes = 2 * 1024 * 1024 // 2 MiB streaming chunks
    private static let maxADRPWindowBytes: UInt64 = 16 * 4 // 16 instructions max ADRP->use distance
    private static let maxIndirectionSectionBytes: UInt64 = 16 * 1024 * 1024
    private static let attrPureInstructions: UInt32 = 0x8000_0000

    private struct TargetBinding {
        let canonicalTarget: UInt64
        let viaSection: String?
    }

    static func scanXrefs(
        context: LCMachOParsedSliceContext,
        rootURL: URL,
        needsSecurityScope: Bool,
        targetAddresses: Set<UInt64>,
        targetLabels: [UInt64: String] = [:],
        functionStarts: [LCMachOFunctionStart] = [],
        symbolMap: [UInt64: String] = [:],
        maxHits: Int = 128
    ) throws -> [LCMachOXrefHit] {
        if context.overview.header.isEncrypted {
            throw LCMachOInspectorError.encryptedBinaryCannotDump
        }
        guard context.overview.selectedSlice.is64Bit, !context.overview.selectedSlice.isByteSwapped else {
            throw LCMachOInspectorError.unsupportedArchitecture(context.overview.selectedSlice.architectureName)
        }
        guard !targetAddresses.isEmpty, maxHits > 0 else {
            return []
        }

        let hitLimit = min(maxHits, 2048)

        return try LCFileExplorerService.withSecurityScope(rootURL: rootURL, needsSecurityScope: needsSecurityScope) {
            let reader = try LCBoundedFileReader(url: context.overview.fileURL)
            let vmMap = context.vmMap
            let fixups = context.chainedFixups

            // 1. Expand targetAddresses through Mach-O pointer tables, __cfstring, and __stubs
            var effectiveTargets: [UInt64: TargetBinding] = [:]
            effectiveTargets.reserveCapacity(targetAddresses.count * 2)
            for addr in targetAddresses {
                effectiveTargets[addr] = TargetBinding(canonicalTarget: addr, viaSection: nil)
            }

            expandPointerTableIndirections(
                reader: reader,
                vmMap: vmMap,
                fixups: fixups,
                directTargets: targetAddresses,
                effectiveTargets: &effectiveTargets
            )
            expandCFStringIndirections(
                reader: reader,
                vmMap: vmMap,
                fixups: fixups,
                directTargets: targetAddresses,
                effectiveTargets: &effectiveTargets
            )
            expandStubIndirections(
                reader: reader,
                vmMap: vmMap,
                effectiveTargets: &effectiveTargets
            )

            // 2. Prepare sorted function table for O(log N) hit attribution
            let sortedStarts: [LCMachOFunctionStart]
            if functionStarts.count > 1 && !isSorted(functionStarts) {
                sortedStarts = functionStarts.sorted { $0.startAddress < $1.startAddress }
            } else {
                sortedStarts = functionStarts
            }

            let sortedSymbolAddrs: [UInt64] = sortedStarts.isEmpty
                ? symbolMap.keys.sorted()
                : []

            // 3. Identify code sections to scan (__TEXT,__text first, plus any other pure-instruction sections)
            let codeSections = selectCodeSections(from: vmMap)
            var hits: [LCMachOXrefHit] = []
            hits.reserveCapacity(min(hitLimit, 64))
            var seenHitIDs = Set<String>()

            // Per-register ADRP tracking buffers (x0..x30)
            var adrpPages = [UInt64](repeating: 0, count: 31)
            var adrpPCs = [UInt64](repeating: 0, count: 31)
            var adrpValid = [Bool](repeating: false, count: 31)

            func resetADRPAll() {
                for r in 0..<31 { adrpValid[r] = false }
            }

            func recordHit(
                fromAddress: UInt64,
                word: UInt32,
                binding: TargetBinding,
                baseKind: String
            ) {
                let kind = binding.viaSection.map { "\(baseKind) (via \($0))" } ?? baseKind
                let hitID = String(format: "0x%llx->0x%llx:%@", fromAddress, binding.canonicalTarget, kind)
                guard seenHitIDs.insert(hitID).inserted else { return }

                let (fnAddr, fnName) = attributeFunction(
                    for: fromAddress,
                    sortedStarts: sortedStarts,
                    sortedSymbolAddrs: sortedSymbolAddrs,
                    symbolMap: symbolMap
                )

                let disasm = LCARM64Disassembler.disassembleInstruction(word, pc: fromAddress)
                let label = targetLabels[binding.canonicalTarget]
                    ?? symbolMap[binding.canonicalTarget]
                let insnText: String
                if let label, !label.isEmpty {
                    insnText = "\(disasm) ; \(label)"
                } else {
                    insnText = disasm
                }

                hits.append(LCMachOXrefHit(
                    id: hitID,
                    fromAddress: fromAddress,
                    fromFunctionAddress: fnAddr,
                    fromFunctionName: fnName,
                    targetAddress: binding.canonicalTarget,
                    targetLabel: label,
                    kind: kind,
                    instructionText: insnText
                ))
            }

            // 4. Stream each code section in 2 MiB chunks
            for section in codeSections {
                if hits.count >= hitLimit { break }
                try Task.checkCancellation()
                guard section.size >= 4, section.fileOffset < vmMap.sliceSize else { continue }
                let availInSlice = vmMap.sliceSize - section.fileOffset
                let totalBytes = min(section.size, availInSlice)
                let alignedTotal = totalBytes & ~UInt64(0x3)
                guard alignedTotal >= 4 else { continue }

                resetADRPAll()
                var offsetInSection: UInt64 = 0

                while offsetInSection < alignedTotal && hits.count < hitLimit {
                    try Task.checkCancellation()
                    let remaining = alignedTotal - offsetInSection
                    let readLen = Int(min(UInt64(chunkBytes), remaining)) & ~0x3
                    guard readLen >= 4 else { break }

                    let chunkData = try reader.readSliceData(
                        sliceOffset: vmMap.sliceOffset,
                        sliceSize: vmMap.sliceSize,
                        relativeOffset: section.fileOffset &+ offsetInSection,
                        count: readLen
                    )

                    let chunkBaseVM = section.vmAddress &+ offsetInSection
                    let wordCount = chunkData.count / 4

                    chunkData.withUnsafeBytes { rawBuf in
                        guard let basePtr = rawBuf.baseAddress else { return }
                        for i in 0..<wordCount {
                            if hits.count >= hitLimit { break }

                            var rawLE: UInt32 = 0
                            memcpy(&rawLE, basePtr.advanced(by: i * 4), 4)
                            let word = UInt32(littleEndian: rawLE)
                            let pc = chunkBaseVM &+ UInt64(i * 4)

                            // Fast-path A: ADRP xd, page
                            if (word & 0x9F000000) == 0x90000000 {
                                let rd = Int(word & 0x1F)
                                if rd < 31 {
                                    let imm21 = (UInt64((word >> 5) & 0x7FFFF) << 2) | UInt64((word >> 29) & 0x3)
                                    let delta = signExtend(imm21, bits: 21) << 12
                                    let page = UInt64(bitPattern: Int64(bitPattern: pc & ~UInt64(0xFFF)) &+ delta)
                                    adrpPages[rd] = page
                                    adrpPCs[rd] = pc
                                    adrpValid[rd] = true
                                }
                                continue
                            }

                            // Fast-path B: ADR xd, target
                            if (word & 0x9F000000) == 0x10000000 {
                                let rd = Int(word & 0x1F)
                                let imm21 = (UInt64((word >> 5) & 0x7FFFF) << 2) | UInt64((word >> 29) & 0x3)
                                let delta = signExtend(imm21, bits: 21)
                                let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
                                if rd < 31 { adrpValid[rd] = false }
                                if let binding = effectiveTargets[target] {
                                    recordHit(fromAddress: pc, word: word, binding: binding, baseKind: "adr")
                                }
                                continue
                            }

                            // Fast-path C: B / BL imm26
                            let top6 = word & 0xFC000000
                            if top6 == 0x14000000 || top6 == 0x94000000 {
                                let delta = signExtend(UInt64(word & 0x03FFFFFF), bits: 26) << 2
                                let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
                                let isBL = (top6 == 0x94000000)
                                if let binding = effectiveTargets[target] {
                                    recordHit(fromAddress: pc, word: word, binding: binding, baseKind: isBL ? "bl" : "b")
                                }
                                if isBL {
                                    for r in 0...18 { adrpValid[r] = false }
                                } else {
                                    resetADRPAll()
                                }
                                continue
                            }

                            // Fast-path D: B.cond imm19
                            if (word & 0xFF000010) == 0x54000000 {
                                let delta = signExtend(UInt64((word >> 5) & 0x7FFFF), bits: 19) << 2
                                let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
                                if let binding = effectiveTargets[target] {
                                    recordHit(fromAddress: pc, word: word, binding: binding, baseKind: "b.cond")
                                }
                                continue
                            }

                            // Fast-path E: CBZ / CBNZ
                            let cbOp = word & 0x7F000000
                            if cbOp == 0x34000000 || cbOp == 0x35000000 {
                                let delta = signExtend(UInt64((word >> 5) & 0x7FFFF), bits: 19) << 2
                                let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
                                if let binding = effectiveTargets[target] {
                                    recordHit(
                                        fromAddress: pc,
                                        word: word,
                                        binding: binding,
                                        baseKind: cbOp == 0x35000000 ? "cbnz" : "cbz"
                                    )
                                }
                                continue
                            }

                            // Fast-path F: ADD (64-bit immediate) -> ADRP + ADD
                            if (word & 0xFF800000) == 0x91000000 {
                                let rn = Int((word >> 5) & 0x1F)
                                let rd = Int(word & 0x1F)
                                if rn < 31 && adrpValid[rn] {
                                    if pc &- adrpPCs[rn] <= maxADRPWindowBytes {
                                        let shift = ((word >> 22) & 1) == 1 ? 12 : 0
                                        let imm = UInt64(((word >> 10) & 0xFFF) << shift)
                                        let resolved = adrpPages[rn] &+ imm
                                        if let binding = effectiveTargets[resolved] {
                                            recordHit(fromAddress: pc, word: word, binding: binding, baseKind: "adrp+add")
                                        }
                                    } else {
                                        adrpValid[rn] = false
                                    }
                                }
                                if rd < 31 { adrpValid[rd] = false }
                                continue
                            }

                            // Fast-path G: LDR / STR unsigned immediate -> ADRP + LDR/STR
                            if (word & 0x3B000000) == 0x39000000 {
                                let rn = Int((word >> 5) & 0x1F)
                                let rt = Int(word & 0x1F)
                                let isSIMD = ((word >> 26) & 1) != 0
                                let size = (word >> 30) & 3
                                let opc = (word >> 22) & 3
                                let scale: UInt32 = (isSIMD && size == 0 && (opc & 2) != 0) ? 4 : size
                                let isLoad = isSIMD ? ((opc & 1) != 0) : (opc != 0)
                                if rn < 31 && adrpValid[rn] {
                                    if pc &- adrpPCs[rn] <= maxADRPWindowBytes {
                                        let imm = UInt64(((word >> 10) & 0xFFF) << scale)
                                        let resolved = adrpPages[rn] &+ imm
                                        if let binding = effectiveTargets[resolved] {
                                            recordHit(
                                                fromAddress: pc,
                                                word: word,
                                                binding: binding,
                                                baseKind: isLoad ? "adrp+ldr" : "adrp+str"
                                            )
                                        }
                                    } else {
                                        adrpValid[rn] = false
                                    }
                                }
                                if !isSIMD && isLoad && rt < 31 {
                                    adrpValid[rt] = false
                                }
                                continue
                            }

                            // Fast-path H: LDR literal
                            if (word & 0x3B000000) == 0x18000000 {
                                let delta = signExtend(UInt64((word >> 5) & 0x7FFFF), bits: 19) << 2
                                let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
                                let isSIMD = ((word >> 26) & 1) != 0
                                let rt = Int(word & 0x1F)
                                if !isSIMD && rt < 31 { adrpValid[rt] = false }
                                if let binding = effectiveTargets[target] {
                                    recordHit(fromAddress: pc, word: word, binding: binding, baseKind: "ldr_literal")
                                }
                                continue
                            }

                            // Fast-path I: Basic block terminators & indirect calls
                            if word == 0xD65F03C0 || word == 0xD65F0BFF || word == 0xD65F0FFF {
                                resetADRPAll()
                                continue
                            }
                            if (word & 0xFE000000) == 0xD6000000 {
                                // BR / BLR / BLRAA*
                                if ((word >> 21) & 3) == 1 {
                                    for r in 0...18 { adrpValid[r] = false }
                                } else {
                                    resetADRPAll()
                                }
                                continue
                            }

                            // Conservative register invalidation for ALU / MOV / LDP / LDUR writing GPR Rd
                            let op0 = (word >> 25) & 0xF
                            if op0 == 0b1000 || op0 == 0b1001 || op0 == 0b0101 || op0 == 0b1101 {
                                let rd = Int(word & 0x1F)
                                if rd < 31 { adrpValid[rd] = false }
                            } else if (word & 0x3E400000) == 0x28400000 {
                                // LDP (GPR)
                                let rt = Int(word & 0x1F)
                                let rt2 = Int((word >> 10) & 0x1F)
                                if rt < 31 { adrpValid[rt] = false }
                                if rt2 < 31 { adrpValid[rt2] = false }
                            } else if (word & 0x3F000000) == 0x38000000 {
                                // LDUR / pre / post / reg-offset GPR load
                                let opc = (word >> 22) & 3
                                if opc != 0 {
                                    let rt = Int(word & 0x1F)
                                    if rt < 31 { adrpValid[rt] = false }
                                }
                            }
                        }
                    }

                    offsetInSection &+= UInt64(readLen)
                }
            }

            return hits
        }
    }

    // MARK: - Mach-O Indirection Expansion

    private static func expandPointerTableIndirections(
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        fixups: LCMachOChainedFixupsDecoder,
        directTargets: Set<UInt64>,
        effectiveTargets: inout [UInt64: TargetBinding]
    ) {
        let tableNames: Set<String> = [
            "__objc_selrefs",
            "__objc_classrefs",
            "__objc_superrefs",
            "__objc_protorefs",
            "__got",
            "__auth_got",
            "__la_symbol_ptr",
            "__nl_symbol_ptr",
            "__auth_ptr"
        ]

        for sec in vmMap.sections where tableNames.contains(sec.sectionName) {
            guard sec.size >= 8,
                  sec.size <= maxIndirectionSectionBytes,
                  sec.fileOffset < vmMap.sliceSize else { continue }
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
                let resolved = fixups.resolvePointer(rawValue: rawPtr, atVMAddress: slotVM)
                if let targetVM = resolved.vmAddress, directTargets.contains(targetVM) {
                    if effectiveTargets[slotVM] == nil {
                        effectiveTargets[slotVM] = TargetBinding(
                            canonicalTarget: targetVM,
                            viaSection: sec.sectionName
                        )
                    }
                }
            }
        }
    }

    private static func expandCFStringIndirections(
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        fixups: LCMachOChainedFixupsDecoder,
        directTargets: Set<UInt64>,
        effectiveTargets: inout [UInt64: TargetBinding]
    ) {
        let structSize = 32
        for sec in vmMap.sections(named: "__cfstring") {
            guard sec.size >= UInt64(structSize),
                  sec.size <= maxIndirectionSectionBytes,
                  sec.fileOffset < vmMap.sliceSize else { continue }
            let avail = vmMap.sliceSize - sec.fileOffset
            let toRead = (Int(min(sec.size, avail)) / structSize) * structSize
            guard toRead >= structSize,
                  let data = try? reader.readSliceData(
                      sliceOffset: vmMap.sliceOffset,
                      sliceSize: vmMap.sliceSize,
                      relativeOffset: sec.fileOffset,
                      count: toRead
                  ) else { continue }

            let count = data.count / structSize
            for i in 0..<count {
                let off = i * structSize
                let cfVM = sec.vmAddress &+ UInt64(off)
                guard let rawDataPtr = data.lcReadUInt64(at: off + 16), rawDataPtr != 0 else { continue }
                let resolved = fixups.resolvePointer(rawValue: rawDataPtr, atVMAddress: cfVM &+ 16)
                if let strVM = resolved.vmAddress, directTargets.contains(strVM) {
                    if effectiveTargets[cfVM] == nil {
                        effectiveTargets[cfVM] = TargetBinding(
                            canonicalTarget: strVM,
                            viaSection: "__cfstring"
                        )
                    }
                }
            }
        }
    }

    private static func expandStubIndirections(
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        effectiveTargets: inout [UInt64: TargetBinding]
    ) {
        let stubNames: Set<String> = ["__stubs", "__auth_stubs"]
        for sec in vmMap.sections where stubNames.contains(sec.sectionName) {
            guard sec.size >= 12,
                  sec.size <= maxIndirectionSectionBytes,
                  sec.fileOffset < vmMap.sliceSize else { continue }
            let avail = vmMap.sliceSize - sec.fileOffset
            let toRead = Int(min(sec.size, avail)) & ~0x3
            guard toRead >= 12,
                  let data = try? reader.readSliceData(
                      sliceOffset: vmMap.sliceOffset,
                      sliceSize: vmMap.sliceSize,
                      relativeOffset: sec.fileOffset,
                      count: toRead
                  ) else { continue }

            // Walk 4-byte aligned instructions looking for standard ARM64 stub sequences:
            //   adrp x16/x17, page
            //   ldr  x16/x17, [x16/x17, #uimm]   (or add x16, x16, #imm)
            //   br   x16/x17 / braa x16, ...
            let wordCount = data.count / 4
            var i = 0
            while i + 1 < wordCount {
                guard let w0 = data.lcReadUInt32(at: i * 4),
                      let w1 = data.lcReadUInt32(at: (i + 1) * 4) else {
                    i += 1
                    continue
                }
                if (w0 & 0x9F000000) == 0x90000000 {
                    let rd0 = w0 & 0x1F
                    let stubVM = sec.vmAddress &+ UInt64(i * 4)
                    let imm21 = (UInt64((w0 >> 5) & 0x7FFFF) << 2) | UInt64((w0 >> 29) & 0x3)
                    let delta = signExtend(imm21, bits: 21) << 12
                    let page = UInt64(bitPattern: Int64(bitPattern: stubVM & ~UInt64(0xFFF)) &+ delta)

                    var resolvedSlot: UInt64? = nil
                    if (w1 & 0xFFC00000) == 0xF9400000 && ((w1 >> 5) & 0x1F) == rd0 {
                        let imm = UInt64(((w1 >> 10) & 0xFFF) * 8)
                        resolvedSlot = page &+ imm
                    } else if (w1 & 0xFF800000) == 0x91000000 && ((w1 >> 5) & 0x1F) == rd0 {
                        let shift = ((w1 >> 22) & 1) == 1 ? 12 : 0
                        let imm = UInt64(((w1 >> 10) & 0xFFF) << shift)
                        resolvedSlot = page &+ imm
                    }

                    if let slotVM = resolvedSlot, let binding = effectiveTargets[slotVM] {
                        if effectiveTargets[stubVM] == nil {
                            effectiveTargets[stubVM] = TargetBinding(
                                canonicalTarget: binding.canonicalTarget,
                                viaSection: sec.sectionName
                            )
                        }
                        i += 3
                        continue
                    }
                }
                i += 1
            }
        }
    }

    // MARK: - Section Selection & Function Attribution

    private static func selectCodeSections(from vmMap: LCMachOVMMap) -> [LCMachOSectionInfo] {
        var primary: [LCMachOSectionInfo] = []
        var secondary: [LCMachOSectionInfo] = []
        for sec in vmMap.sections where sec.segmentName == "__TEXT" && sec.size >= 4 {
            if sec.sectionName == "__text" {
                primary.append(sec)
            } else if sec.sectionName == "__stubs" || sec.sectionName == "__auth_stubs" || sec.sectionName == "__stub_helper" {
                continue
            } else if (sec.flags & attrPureInstructions) != 0 {
                secondary.append(sec)
            }
        }
        return primary + secondary
    }

    private static func attributeFunction(
        for address: UInt64,
        sortedStarts: [LCMachOFunctionStart],
        sortedSymbolAddrs: [UInt64],
        symbolMap: [UInt64: String]
    ) -> (address: UInt64?, name: String?) {
        if !sortedStarts.isEmpty {
            var lo = 0
            var hi = sortedStarts.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if sortedStarts[mid].startAddress <= address {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            let idx = lo - 1
            if idx >= 0 {
                let fn = sortedStarts[idx]
                if fn.endAddress == nil || address < fn.endAddress! {
                    return (fn.startAddress, symbolMap[fn.startAddress])
                }
            }
        }

        if !sortedSymbolAddrs.isEmpty {
            var lo = 0
            var hi = sortedSymbolAddrs.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if sortedSymbolAddrs[mid] <= address {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            let idx = lo - 1
            if idx >= 0 {
                let symAddr = sortedSymbolAddrs[idx]
                // Only attribute if reasonably close (< 256 KiB)
                if address >= symAddr && (address - symAddr) < 256 * 1024 {
                    return (symAddr, symbolMap[symAddr])
                }
            }
        }

        return (nil, nil)
    }

    private static func isSorted(_ items: [LCMachOFunctionStart]) -> Bool {
        for i in 1..<items.count {
            if items[i].startAddress < items[i - 1].startAddress { return false }
        }
        return true
    }

    private static func signExtend(_ value: UInt64, bits: Int) -> Int64 {
        let shift = 64 - bits
        return Int64(bitPattern: value << shift) >> shift
    }
}
