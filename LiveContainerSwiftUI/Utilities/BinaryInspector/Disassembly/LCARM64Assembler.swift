//
//  LCARM64Assembler.swift
//  LiveContainerSwiftUI
//
//  100% pure-Swift 6 AArch64 (ARM64 / ARM64e) assembler with PC-relative
//  encoding and automatic round-trip verification via `LCARM64Disassembler`.
//  Zero external dependencies (AGPL-3.0 compatible).
//

import Foundation

/// A single assembled ARM64 instruction word with round-trip verification.
struct LCARM64AssembledInstruction: Identifiable, Hashable, Sendable {
    let address: UInt64
    let word: UInt32
    let hex: String
    let source: String
    let verifiedDisassembly: String

    var id: UInt64 { address }
}

/// Errors thrown by ``LCARM64Assembler`` during parsing, range checking, or encoding.
enum LCARM64AssemblerError: LocalizedError, Sendable {
    case emptySource
    case unalignedStartAddress(UInt64)
    case syntaxError(line: String, reason: String)
    case unsupportedInstruction(String)
    case invalidRegister(token: String, line: String)
    case invalidImmediate(token: String, line: String)
    case outOfRange(detail: String, line: String)
    case verificationFailed(source: String, word: UInt32, decoded: String)

    var errorDescription: String? {
        switch self {
        case .emptySource:
            return "ARM64 assembly input is empty."
        case let .unalignedStartAddress(addr):
            return String(format: "Start address 0x%llx is not 4-byte aligned for ARM64 instructions.", addr)
        case let .syntaxError(line, reason):
            return "Assembly syntax error in '\(line)': \(reason)"
        case let .unsupportedInstruction(mn):
            return "Unsupported ARM64 instruction '\(mn)'."
        case let .invalidRegister(token, line):
            return "Invalid register '\(token)' in '\(line)'."
        case let .invalidImmediate(token, line):
            return "Invalid immediate/address '\(token)' in '\(line)'."
        case let .outOfRange(detail, line):
            return "Encoding out of range in '\(line)': \(detail)"
        case let .verificationFailed(source, word, decoded):
            return String(format: "Round-trip disassembly verification failed for '%@' (0x%08x -> '%@').", source, word, decoded)
        }
    }
}

/// Pure-Swift AArch64 assembler supporting multi-instruction patches, PC-relative
/// branch/adr/adrp resolution, multi-word immediate synthesis, and round-trip verification.
enum LCARM64Assembler {
    private struct ParsedRegister {
        let index: UInt32   // 0..31
        let is64: Bool
        let isSP: Bool      // true for sp/wsp, false for xzr/wzr

        var isZR: Bool {
            index == 31 && !isSP
        }
    }

    private static let conditionMap: [String: UInt32] = [
        "eq": 0x0, "ne": 0x1,
        "cs": 0x2, "hs": 0x2,
        "cc": 0x3, "lo": 0x3,
        "mi": 0x4, "pl": 0x5,
        "vs": 0x6, "vc": 0x7,
        "hi": 0x8, "ls": 0x9,
        "ge": 0xA, "lt": 0xB,
        "gt": 0xC, "le": 0xD,
        "al": 0xE, "nv": 0xF
    ]

    // MARK: - Public API

    static func assemble(
        _ source: String,
        startAddress: UInt64 = 0
    ) throws -> [LCARM64AssembledInstruction] {
        guard (startAddress & 0x3) == 0 else {
            throw LCARM64AssemblerError.unalignedStartAddress(startAddress)
        }

        let statements = splitStatements(source)
        guard !statements.isEmpty else {
            throw LCARM64AssemblerError.emptySource
        }

        var output: [LCARM64AssembledInstruction] = []
        output.reserveCapacity(statements.count)
        var pc = startAddress

        for stmt in statements {
            let words = try encodeStatement(stmt, pc: pc)
            for (idx, word) in words.enumerated() {
                let addr = pc
                let decoded = LCARM64Disassembler.disassembleInstruction(word, pc: addr)
                if decoded.hasPrefix(".long ") {
                    throw LCARM64AssemblerError.verificationFailed(source: stmt, word: word, decoded: decoded)
                }
                let srcLabel = words.count == 1 ? stmt : "\(stmt) [part \(idx + 1)/\(words.count)]"
                output.append(LCARM64AssembledInstruction(
                    address: addr,
                    word: word,
                    hex: formatWordLEHex(word),
                    source: srcLabel,
                    verifiedDisassembly: decoded
                ))
                pc &+= 4
            }
        }

        return output
    }

    static func assembleToBytes(
        _ source: String,
        startAddress: UInt64 = 0
    ) throws -> Data {
        let assembled = try assemble(source, startAddress: startAddress)
        var data = Data(capacity: assembled.count * 4)
        for insn in assembled {
            var le = insn.word.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    // MARK: - Statement Splitting & Tokenization

    private static func splitStatements(_ source: String) -> [String] {
        var result: [String] = []
        for rawLine in source.components(separatedBy: .newlines) {
            // Strip '//' comment to end of line
            let withoutComment: String
            if let range = rawLine.range(of: "//") {
                withoutComment = String(rawLine[..<range.lowerBound])
            } else {
                withoutComment = rawLine
            }
            for part in withoutComment.split(separator: ";") {
                let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    result.append(trimmed)
                }
            }
        }
        return result
    }

    /// Splits the operand string by top-level commas (ignoring commas inside `[...]`).
    private static func splitOperands(_ operandString: String) -> [String] {
        var operands: [String] = []
        var current = ""
        var bracketDepth = 0
        for ch in operandString {
            if ch == "[" {
                bracketDepth += 1
                current.append(ch)
            } else if ch == "]" {
                bracketDepth = max(0, bracketDepth - 1)
                current.append(ch)
            } else if ch == "," && bracketDepth == 0 {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    operands.append(trimmed)
                }
                current = ""
            } else {
                current.append(ch)
            }
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            operands.append(tail)
        }
        return operands
    }

    // MARK: - Instruction Dispatcher

    private static func encodeStatement(_ line: String, pc: UInt64) throws -> [UInt32] {
        // Split mnemonic (first whitespace-delimited token) and operand tail
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let mnemonic: String
        let operandTail: String
        if let wsIdx = trimmed.firstIndex(where: { $0.isWhitespace }) {
            mnemonic = String(trimmed[..<wsIdx]).lowercased()
            operandTail = String(trimmed[wsIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            mnemonic = trimmed.lowercased()
            operandTail = ""
        }
        let ops = operandTail.isEmpty ? [] : splitOperands(operandTail)

        // Zero-operand / hints / PAC / exceptions
        switch mnemonic {
        case "nop":
            try requireCount(ops, 0, line: line)
            return [0xD503201F]
        case "yield":
            try requireCount(ops, 0, line: line)
            return [0xD503203F]
        case "retaa":
            try requireCount(ops, 0, line: line)
            return [0xD65F0BFF]
        case "retab":
            try requireCount(ops, 0, line: line)
            return [0xD65F0FFF]
        case "paciasp":
            try requireCount(ops, 0, line: line)
            return [0xD503233F]
        case "pacibsp":
            try requireCount(ops, 0, line: line)
            return [0xD503237F]
        case "autiasp":
            try requireCount(ops, 0, line: line)
            return [0xD50323BF]
        case "autibsp":
            try requireCount(ops, 0, line: line)
            return [0xD50323FF]
        case "xpaclri":
            try requireCount(ops, 0, line: line)
            return [0xD50320FF]
        case "bti":
            if ops.isEmpty { return [0xD503241F] }
            try requireCount(ops, 1, line: line)
            switch ops[0].lowercased() {
            case "c": return [0xD503245F]
            case "j": return [0xD503249F]
            case "jc": return [0xD50324DF]
            default:
                throw LCARM64AssemblerError.syntaxError(line: line, reason: "Expected bti target 'c', 'j', or 'jc'.")
            }
        case "ret":
            if ops.isEmpty { return [0xD65F03C0] }
            try requireCount(ops, 1, line: line)
            let rn = try parseGPR(ops[0], allowSP: false, line: line)
            guard rn.is64 else { throw LCARM64AssemblerError.invalidRegister(token: ops[0], line: line) }
            return [0xD65F0000 | (rn.index << 5)]
        case "br", "blr", "braaz", "brabz", "blraaz", "blrabz":
            try requireCount(ops, 1, line: line)
            let rn = try parseGPR(ops[0], allowSP: false, line: line)
            guard rn.is64 else { throw LCARM64AssemblerError.invalidRegister(token: ops[0], line: line) }
            let base: UInt32
            switch mnemonic {
            case "br": base = 0xD61F0000
            case "blr": base = 0xD63F0000
            case "braaz": base = 0xD61F081F
            case "brabz": base = 0xD61F0C1F
            case "blraaz": base = 0xD63F081F
            default: base = 0xD63F0C1F
            }
            return [base | (rn.index << 5)]
        case "braa", "brab", "blraa", "blrab":
            try requireCount(ops, 2, line: line)
            let rn = try parseGPR(ops[0], allowSP: false, line: line)
            let rm = try parseGPR(ops[1], allowSP: true, allowZR: false, line: line)
            guard rn.is64, rm.is64 else {
                throw LCARM64AssemblerError.syntaxError(line: line, reason: "\(mnemonic) requires 64-bit registers.")
            }
            let base: UInt32
            switch mnemonic {
            case "braa": base = 0xD71F0800
            case "brab": base = 0xD71F0C00
            case "blraa": base = 0xD73F0800
            default: base = 0xD73F0C00
            }
            return [base | (rn.index << 5) | rm.index]
        case "brk", "svc", "hlt":
            let imm16: UInt32
            if ops.isEmpty && mnemonic == "brk" {
                imm16 = 0
            } else {
                try requireCount(ops, 1, line: line)
                let val = try parseUnsignedImm(ops[0], line: line)
                guard val <= 0xFFFF else {
                    throw LCARM64AssemblerError.outOfRange(detail: "\(mnemonic) immediate must fit in 16 bits (0..0xffff).", line: line)
                }
                imm16 = UInt32(val)
            }
            let base: UInt32 = (mnemonic == "svc") ? 0xD4000001 : ((mnemonic == "hlt") ? 0xD4400000 : 0xD4200000)
            return [base | (imm16 << 5)]
        default:
            break
        }

        // Branches
        if mnemonic == "b" || mnemonic == "bl" {
            try requireCount(ops, 1, line: line)
            let delta = try parsePCRelativeOffset(ops[0], pc: pc, line: line)
            let imm26 = try encodeSignedBranchImm(delta: delta, bits: 26, shift: 2, line: line)
            let base: UInt32 = (mnemonic == "bl") ? 0x94000000 : 0x14000000
            return [base | imm26]
        }

        if mnemonic.hasPrefix("b.") {
            let condName = String(mnemonic.dropFirst(2))
            guard let condCode = conditionMap[condName] else {
                throw LCARM64AssemblerError.unsupportedInstruction(mnemonic)
            }
            try requireCount(ops, 1, line: line)
            let delta = try parsePCRelativeOffset(ops[0], pc: pc, line: line)
            let imm19 = try encodeSignedBranchImm(delta: delta, bits: 19, shift: 2, line: line)
            return [0x54000000 | (imm19 << 5) | condCode]
        }

        if mnemonic == "cbz" || mnemonic == "cbnz" {
            try requireCount(ops, 2, line: line)
            let rt = try parseGPR(ops[0], allowSP: false, line: line)
            let delta = try parsePCRelativeOffset(ops[1], pc: pc, line: line)
            let imm19 = try encodeSignedBranchImm(delta: delta, bits: 19, shift: 2, line: line)
            let sf: UInt32 = rt.is64 ? 0x80000000 : 0
            let op: UInt32 = (mnemonic == "cbnz") ? 0x35000000 : 0x34000000
            return [sf | op | (imm19 << 5) | rt.index]
        }

        if mnemonic == "tbz" || mnemonic == "tbnz" {
            try requireCount(ops, 3, line: line)
            let rt = try parseGPR(ops[0], allowSP: false, line: line)
            let bit = try parseUnsignedImm(ops[1], line: line)
            let maxBit: UInt64 = rt.is64 ? 63 : 31
            guard bit <= maxBit else {
                throw LCARM64AssemblerError.outOfRange(detail: "Bit index #\(bit) out of range (0..\(maxBit)).", line: line)
            }
            let delta = try parsePCRelativeOffset(ops[2], pc: pc, line: line)
            let imm14 = try encodeSignedBranchImm(delta: delta, bits: 14, shift: 2, line: line)
            let b5: UInt32 = UInt32((bit >> 5) & 1) << 31
            let b40: UInt32 = UInt32(bit & 0x1F) << 19
            let op: UInt32 = (mnemonic == "tbnz") ? 0x37000000 : 0x36000000
            return [b5 | op | b40 | (imm14 << 5) | rt.index]
        }

        // ADR / ADRP
        if mnemonic == "adr" || mnemonic == "adrp" {
            try requireCount(ops, 2, line: line)
            let rd = try parseGPR(ops[0], allowSP: false, line: line)
            guard rd.is64 else {
                throw LCARM64AssemblerError.syntaxError(line: line, reason: "\(mnemonic) destination must be a 64-bit x register.")
            }
            if mnemonic == "adr" {
                let delta = try parsePCRelativeOffset(ops[1], pc: pc, line: line)
                let minVal = -(Int64(1) << 20)
                let maxVal = (Int64(1) << 20) - 1
                guard delta >= minVal && delta <= maxVal else {
                    throw LCARM64AssemblerError.outOfRange(detail: "adr offset \(delta) exceeds ±1 MiB range.", line: line)
                }
                let imm21 = UInt32(bitPattern: Int32(delta)) & 0x1FFFFF
                let immlo = imm21 & 0x3
                let immhi = (imm21 >> 2) & 0x7FFFF
                return [0x10000000 | (immlo << 29) | (immhi << 5) | rd.index]
            } else {
                let pageDelta = try parseADRPPageDelta(ops[1], pc: pc, line: line)
                let minVal = -(Int64(1) << 20)
                let maxVal = (Int64(1) << 20) - 1
                guard pageDelta >= minVal && pageDelta <= maxVal else {
                    throw LCARM64AssemblerError.outOfRange(detail: "adrp page offset \(pageDelta) exceeds ±4 GiB range.", line: line)
                }
                let imm21 = UInt32(bitPattern: Int32(pageDelta)) & 0x1FFFFF
                let immlo = imm21 & 0x3
                let immhi = (imm21 >> 2) & 0x7FFFF
                return [0x90000000 | (immlo << 29) | (immhi << 5) | rd.index]
            }
        }

        // MOV / MOVZ / MOVN / MOVK
        if mnemonic == "mov" {
            return try encodeMov(ops: ops, line: line)
        }
        if mnemonic == "movz" || mnemonic == "movn" || mnemonic == "movk" {
            return [try encodeMoveWide(mnemonic: mnemonic, ops: ops, line: line)]
        }

        // ADD / ADDS / SUB / SUBS / CMP / CMN
        if mnemonic == "add" || mnemonic == "adds" || mnemonic == "sub" || mnemonic == "subs" {
            return [try encodeAddSub(mnemonic: mnemonic, ops: ops, line: line)]
        }
        if mnemonic == "cmp" || mnemonic == "cmn" {
            return [try encodeCmpCmn(mnemonic: mnemonic, ops: ops, line: line)]
        }

        // Logical register forms (AND/ANDS/ORR/ORN/EOR/EON/BIC/BICS/MVN/TST)
        if ["and", "ands", "orr", "orn", "eor", "eon", "bic", "bics"].contains(mnemonic) {
            return [try encodeLogicalReg(mnemonic: mnemonic, ops: ops, line: line)]
        }
        if mnemonic == "mvn" {
            try requireCount(ops, 2, line: line)
            let rd = try parseGPR(ops[0], allowSP: false, line: line)
            let rm = try parseGPR(ops[1], allowSP: false, line: line)
            guard rd.is64 == rm.is64 else {
                throw LCARM64AssemblerError.syntaxError(line: line, reason: "Register width mismatch.")
            }
            let sf: UInt32 = rd.is64 ? 0x80000000 : 0
            return [sf | 0x2A2003E0 | (rm.index << 16) | rd.index]
        }
        if mnemonic == "tst" {
            try requireCount(ops, 2, line: line)
            let rn = try parseGPR(ops[0], allowSP: false, line: line)
            let rm = try parseGPR(ops[1], allowSP: false, line: line)
            guard rn.is64 == rm.is64 else {
                throw LCARM64AssemblerError.syntaxError(line: line, reason: "Register width mismatch.")
            }
            let sf: UInt32 = rn.is64 ? 0x80000000 : 0
            return [sf | 0x6A00001F | (rm.index << 16) | (rn.index << 5)]
        }

        // Loads & Stores
        if ["ldr", "str", "ldrb", "strb", "ldrh", "strh"].contains(mnemonic) {
            return [try encodeLoadStoreSingle(mnemonic: mnemonic, ops: ops, line: line)]
        }
        if ["ldur", "stur", "ldurb", "sturb", "ldurh", "sturh"].contains(mnemonic) {
            return [try encodeLoadStoreUnscaled(mnemonic: mnemonic, ops: ops, line: line)]
        }
        if mnemonic == "stp" || mnemonic == "ldp" {
            return [try encodeLoadStorePair(mnemonic: mnemonic, ops: ops, line: line)]
        }

        throw LCARM64AssemblerError.unsupportedInstruction(mnemonic)
    }

    // MARK: - MOV / MOVZ / MOVN / MOVK

    private static func encodeMov(ops: [String], line: String) throws -> [UInt32] {
        try requireCount(ops, 2, line: line)
        let rd = try parseGPR(ops[0], allowSP: true, line: line)

        // Immediate form: mov xd, #imm
        if ops[1].hasPrefix("#") || isNumericLiteral(ops[1]) {
            let signedVal = try parseSignedImm64(ops[1], line: line)
            let bitPattern = UInt64(bitPattern: signedVal)
            if !rd.is64 {
                let rawImm = ops[1].trimmingCharacters(in: .whitespacesAndNewlines)
                let strippedHash = rawImm.hasPrefix("#") ? String(rawImm.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) : rawImm
                let isNegative = strippedHash.hasPrefix("-")
                if isNegative {
                    guard signedVal >= Int64(Int32.min) && signedVal <= Int64(UInt32.max) else {
                        throw LCARM64AssemblerError.outOfRange(
                            detail: "32-bit MOV immediate \(ops[1]) must fit in Int32.min...UInt32.max.",
                            line: line
                        )
                    }
                } else {
                    guard bitPattern <= UInt64(UInt32.max) else {
                        throw LCARM64AssemblerError.outOfRange(
                            detail: "32-bit MOV immediate \(ops[1]) must fit in Int32.min...UInt32.max.",
                            line: line
                        )
                    }
                }
            }

            if rd.isSP {
                // Only logical bitmask immediate (ORR Rd|SP, XZR, #imm) can target SP/WSP.
                let sf: UInt32 = rd.is64 ? 0x80000000 : 0
                let masked: UInt64 = rd.is64 ? bitPattern : (bitPattern & 0xFFFF_FFFF)
                if let bitmask = encodeBitMaskImmediate(masked, regSize: rd.is64 ? 64 : 32) {
                    return [sf | 0x32000000 | (bitmask.n << 22) | (bitmask.immr << 16) | (bitmask.imms << 10) | (31 << 5) | rd.index]
                }
                throw LCARM64AssemblerError.invalidRegister(token: ops[0], line: line)
            }

            return try encodeMovImmediate(rd: rd, value: bitPattern, rdToken: ops[0], line: line)
        }

        // Register form: mov xd, xm (or sp/wsp)
        let rm = try parseGPR(ops[1], allowSP: true, line: line)
        guard rd.is64 == rm.is64 else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "MOV register width mismatch between '\(ops[0])' and '\(ops[1])'.")
        }
        let sf: UInt32 = rd.is64 ? 0x80000000 : 0
        if rd.isSP || rm.isSP {
            // ADD Rd|SP, Rm|SP, #0 encodes reg 31 as SP/WSP, NEVER XZR/WZR.
            if rd.isZR {
                throw LCARM64AssemblerError.invalidRegister(token: ops[0], line: line)
            }
            if rm.isZR {
                throw LCARM64AssemblerError.invalidRegister(token: ops[1], line: line)
            }
            return [sf | 0x11000000 | (rm.index << 5) | rd.index]
        }
        // ORR Rd, XZR/WZR, Rm
        return [sf | 0x2A0003E0 | (rm.index << 16) | rd.index]
    }

    private static func encodeMovImmediate(
        rd: ParsedRegister,
        value: UInt64,
        rdToken: String,
        line: String
    ) throws -> [UInt32] {
        let sf: UInt32 = rd.is64 ? 0x80000000 : 0
        let masked: UInt64 = rd.is64 ? value : (value & 0xFFFF_FFFF)
        let chunks = rd.is64 ? 4 : 2

        // Check single MOVZ (at most 1 non-zero 16-bit chunk)
        var nonZeroChunks: [(hw: UInt32, imm: UInt32)] = []
        for hw in 0..<chunks {
            let part = UInt32((masked >> (hw * 16)) & 0xFFFF)
            if part != 0 {
                nonZeroChunks.append((UInt32(hw), part))
            }
        }
        if nonZeroChunks.isEmpty {
            return [sf | 0x52800000 | rd.index] // movz rd, #0 (safely discards into xzr/wzr)
        }
        if nonZeroChunks.count == 1 {
            let (hw, imm) = nonZeroChunks[0]
            return [sf | 0x52800000 | (hw << 21) | (imm << 5) | rd.index]
        }

        // Check single MOVN (at most 1 non-0xFFFF 16-bit chunk)
        let inverted: UInt64 = rd.is64 ? ~masked : (~masked & 0xFFFF_FFFF)
        var nonZeroInvChunks: [(hw: UInt32, imm: UInt32)] = []
        for hw in 0..<chunks {
            let part = UInt32((inverted >> (hw * 16)) & 0xFFFF)
            if part != 0 {
                nonZeroInvChunks.append((UInt32(hw), part))
            }
        }
        if nonZeroInvChunks.isEmpty {
            return [sf | 0x12800000 | rd.index] // movn rd, #0 -> #-1
        }
        if nonZeroInvChunks.count == 1 {
            let (hw, imm) = nonZeroInvChunks[0]
            return [sf | 0x12800000 | (hw << 21) | (imm << 5) | rd.index]
        }

        // Check single ORR (logical bitmask immediate): Rd=31 encodes SP/WSP, NOT XZR/WZR!
        if let bitmask = encodeBitMaskImmediate(masked, regSize: rd.is64 ? 64 : 32) {
            guard !rd.isZR else {
                throw LCARM64AssemblerError.invalidRegister(token: rdToken, line: line)
            }
            return [sf | 0x32000000 | (bitmask.n << 22) | (bitmask.immr << 16) | (bitmask.imms << 10) | (31 << 5) | rd.index]
        }

        // Multi-instruction synthesis: pick shorter of MOVZ+MOVK vs MOVN+MOVK
        if nonZeroInvChunks.count < nonZeroChunks.count {
            var words: [UInt32] = []
            let first = nonZeroInvChunks[0]
            words.append(sf | 0x12800000 | (first.hw << 21) | (first.imm << 5) | rd.index)
            for item in nonZeroInvChunks.dropFirst() {
                let actualPart = UInt32((masked >> (Int(item.hw) * 16)) & 0xFFFF)
                words.append(sf | 0x72800000 | (item.hw << 21) | (actualPart << 5) | rd.index)
            }
            return words
        } else {
            var words: [UInt32] = []
            let first = nonZeroChunks[0]
            words.append(sf | 0x52800000 | (first.hw << 21) | (first.imm << 5) | rd.index)
            for item in nonZeroChunks.dropFirst() {
                words.append(sf | 0x72800000 | (item.hw << 21) | (item.imm << 5) | rd.index)
            }
            return words
        }
    }

    private static func encodeMoveWide(mnemonic: String, ops: [String], line: String) throws -> UInt32 {
        guard ops.count == 2 || ops.count == 3 else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "\(mnemonic) expects 2 or 3 operands.")
        }
        let rd = try parseGPR(ops[0], allowSP: false, line: line)
        let imm16Val = try parseUnsignedImm(ops[1], line: line)
        guard imm16Val <= 0xFFFF else {
            throw LCARM64AssemblerError.outOfRange(detail: "\(mnemonic) immediate must fit in 16 bits.", line: line)
        }
        var hw: UInt32 = 0
        if ops.count == 3 {
            let shift = try parseShiftOperand(ops[2], expectedKind: "lsl", line: line)
            let validShifts: [UInt32] = rd.is64 ? [0, 16, 32, 48] : [0, 16]
            guard validShifts.contains(shift) else {
                throw LCARM64AssemblerError.outOfRange(detail: "Invalid shift #\(shift) for \(mnemonic).", line: line)
            }
            hw = shift / 16
        }
        let sf: UInt32 = rd.is64 ? 0x80000000 : 0
        let base: UInt32
        switch mnemonic {
        case "movn": base = 0x12800000
        case "movz": base = 0x52800000
        default: base = 0x72800000
        }
        return sf | base | (hw << 21) | (UInt32(imm16Val) << 5) | rd.index
    }

    // MARK: - ADD / ADDS / SUB / SUBS / CMP / CMN

    private static func encodeAddSub(mnemonic: String, ops: [String], line: String) throws -> UInt32 {
        guard ops.count == 3 || ops.count == 4 else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "\(mnemonic) expects 3 or 4 operands.")
        }
        let isSub = mnemonic.hasPrefix("sub")
        let setsFlags = mnemonic.hasSuffix("s")
        let isImmediate = ops[2].hasPrefix("#") || isNumericLiteral(ops[2])
        let rd: ParsedRegister
        let rn: ParsedRegister
        if isImmediate {
            // ADD/SUB immediate: Rd allows SP (not ZR); ADDS/SUBS immediate: Rd allows ZR (not SP).
            // Rn always allows SP (not ZR).
            rd = try parseGPR(ops[0], allowSP: !setsFlags, allowZR: setsFlags, line: line)
            rn = try parseGPR(ops[1], allowSP: true, allowZR: false, line: line)
        } else {
            rd = try parseGPR(ops[0], allowSP: !setsFlags, allowZR: true, line: line)
            rn = try parseGPR(ops[1], allowSP: true, allowZR: true, line: line)
            if rd.isSP || rn.isSP {
                // Extended register encoding: Rn encodes 31 as SP (never ZR);
                // non-flag-setting Rd encodes 31 as SP (never ZR).
                if rn.isZR {
                    throw LCARM64AssemblerError.invalidRegister(token: ops[1], line: line)
                }
                if !setsFlags && rd.isZR {
                    throw LCARM64AssemblerError.invalidRegister(token: ops[0], line: line)
                }
            }
        }
        guard rd.is64 == rn.is64 else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "Register width mismatch in \(mnemonic).")
        }
        return try encodeAddSubCore(isSub: isSub, setsFlags: setsFlags, rd: rd, rn: rn, rhsOp: ops[2], shiftOp: ops.count == 4 ? ops[3] : nil, line: line)
    }

    private static func encodeCmpCmn(mnemonic: String, ops: [String], line: String) throws -> UInt32 {
        guard ops.count == 2 || ops.count == 3 else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "\(mnemonic) expects 2 or 3 operands.")
        }
        let isSub = (mnemonic == "cmp")
        let isImmediate = ops[1].hasPrefix("#") || isNumericLiteral(ops[1])
        let rn = try parseGPR(ops[0], allowSP: true, allowZR: !isImmediate, line: line)
        let rd = ParsedRegister(index: 31, is64: rn.is64, isSP: false) // xzr / wzr
        return try encodeAddSubCore(isSub: isSub, setsFlags: true, rd: rd, rn: rn, rhsOp: ops[1], shiftOp: ops.count == 3 ? ops[2] : nil, line: line)
    }

    private static func encodeAddSubCore(
        isSub: Bool,
        setsFlags: Bool,
        rd: ParsedRegister,
        rn: ParsedRegister,
        rhsOp: String,
        shiftOp: String?,
        line: String
    ) throws -> UInt32 {
        let sf: UInt32 = rn.is64 ? 0x80000000 : 0
        let opBit: UInt32 = isSub ? 0x40000000 : 0
        let sBit: UInt32 = setsFlags ? 0x20000000 : 0

        if rhsOp.hasPrefix("#") || isNumericLiteral(rhsOp) {
            let rawImm = try parseUnsignedImm(rhsOp, line: line)
            var sh: UInt32 = 0
            var imm12: UInt64 = rawImm
            if let shiftOp {
                let shiftAmt = try parseShiftOperand(shiftOp, expectedKind: "lsl", line: line)
                guard shiftAmt == 0 || shiftAmt == 12 else {
                    throw LCARM64AssemblerError.outOfRange(detail: "ADD/SUB immediate shift must be #0 or #12.", line: line)
                }
                sh = shiftAmt == 12 ? 1 : 0
            } else if rawImm > 0xFFF && (rawImm & 0xFFF) == 0 && (rawImm >> 12) <= 0xFFF {
                sh = 1
                imm12 = rawImm >> 12
            }
            guard imm12 <= 0xFFF else {
                throw LCARM64AssemblerError.outOfRange(detail: "Immediate \(rhsOp) does not fit in 12-bit (or lsl #12) ADD/SUB encoding.", line: line)
            }
            return sf | opBit | sBit | 0x11000000 | (sh << 22) | (UInt32(imm12) << 10) | (rn.index << 5) | rd.index
        }

        // Register form (shifted register)
        let rm = try parseGPR(rhsOp, allowSP: false, line: line)
        guard rm.is64 == rn.is64 else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "Register width mismatch in ADD/SUB/CMP.")
        }
        guard !rd.isSP && !rn.isSP else {
            // Extended register form for SP base
            let option: UInt32 = rn.is64 ? 3 : 2 // uxtx / uxtw
            var imm3: UInt32 = 0
            if let shiftOp {
                let shiftAmt = try parseShiftOperand(shiftOp, expectedKind: "lsl", line: line)
                guard shiftAmt <= 4 else {
                    throw LCARM64AssemblerError.outOfRange(detail: "Extended register shift must be 0..4.", line: line)
                }
                imm3 = shiftAmt
            }
            return sf | opBit | sBit | 0x0B200000 | (rm.index << 16) | (option << 13) | (imm3 << 10) | (rn.index << 5) | rd.index
        }

        var shiftKind: UInt32 = 0
        var shiftAmt: UInt32 = 0
        if let shiftOp {
            let parsed = try parseAnyShiftOperand(shiftOp, allowRor: false, line: line)
            let maxAmt: UInt32 = rn.is64 ? 63 : 31
            guard parsed.amount <= maxAmt else {
                throw LCARM64AssemblerError.outOfRange(detail: "Shift amount #\(parsed.amount) exceeds \(maxAmt).", line: line)
            }
            shiftKind = parsed.kind
            shiftAmt = parsed.amount
        }
        return sf | opBit | sBit | 0x0B000000 | (shiftKind << 22) | (rm.index << 16) | (shiftAmt << 10) | (rn.index << 5) | rd.index
    }

    // MARK: - Logical Register

    private static func encodeLogicalReg(mnemonic: String, ops: [String], line: String) throws -> UInt32 {
        guard ops.count == 3 || ops.count == 4 else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "\(mnemonic) expects 3 or 4 operands.")
        }
        let rd = try parseGPR(ops[0], allowSP: false, line: line)
        let rn = try parseGPR(ops[1], allowSP: false, line: line)
        let rm = try parseGPR(ops[2], allowSP: false, line: line)
        guard rd.is64 == rn.is64 && rn.is64 == rm.is64 else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "Register width mismatch in \(mnemonic).")
        }
        var shiftKind: UInt32 = 0
        var shiftAmt: UInt32 = 0
        if ops.count == 4 {
            let parsed = try parseAnyShiftOperand(ops[3], allowRor: true, line: line)
            let maxAmt: UInt32 = rd.is64 ? 63 : 31
            guard parsed.amount <= maxAmt else {
                throw LCARM64AssemblerError.outOfRange(detail: "Shift amount #\(parsed.amount) exceeds \(maxAmt).", line: line)
            }
            shiftKind = parsed.kind
            shiftAmt = parsed.amount
        }
        let sf: UInt32 = rd.is64 ? 0x80000000 : 0
        let opc: UInt32
        let nBit: UInt32
        switch mnemonic {
        case "and": opc = 0; nBit = 0
        case "bic": opc = 0; nBit = 1
        case "orr": opc = 1; nBit = 0
        case "orn": opc = 1; nBit = 1
        case "eor": opc = 2; nBit = 0
        case "eon": opc = 2; nBit = 1
        case "ands": opc = 3; nBit = 0
        default: opc = 3; nBit = 1 // bics
        }
        return sf | (opc << 29) | 0x0A000000 | (shiftKind << 22) | (nBit << 21) | (rm.index << 16) | (shiftAmt << 10) | (rn.index << 5) | rd.index
    }

    // MARK: - Loads & Stores

    private static func encodeLoadStoreSingle(mnemonic: String, ops: [String], line: String) throws -> UInt32 {
        guard ops.count == 2 || ops.count == 3 else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "\(mnemonic) expects a register and memory operand.")
        }
        let rt = try parseGPR(ops[0], allowSP: false, line: line)
        let isLoad = mnemonic.hasPrefix("ldr")

        let size: UInt32
        switch mnemonic {
        case "ldrb", "strb":
            guard !rt.is64 else { throw LCARM64AssemblerError.syntaxError(line: line, reason: "\(mnemonic) requires a 32-bit w register.") }
            size = 0
        case "ldrh", "strh":
            guard !rt.is64 else { throw LCARM64AssemblerError.syntaxError(line: line, reason: "\(mnemonic) requires a 32-bit w register.") }
            size = 1
        default:
            size = rt.is64 ? 3 : 2
        }
        let opc: UInt32 = isLoad ? 1 : 0

        // Post-index form: ldr x0, [sp], #16
        if ops.count == 3 {
            let (rn, innerImm, isPre) = try parseMemoryBracket(ops[1], line: line)
            guard innerImm == nil && !isPre else {
                throw LCARM64AssemblerError.syntaxError(line: line, reason: "Invalid post-index memory syntax.")
            }
            let postImm = try parseSignedImm64(ops[2], line: line)
            guard postImm >= -256 && postImm <= 255 else {
                throw LCARM64AssemblerError.outOfRange(detail: "Post-index offset \(postImm) must be in -256..255.", line: line)
            }
            let imm9 = UInt32(bitPattern: Int32(postImm)) & 0x1FF
            return (size << 30) | 0x38000400 | (opc << 22) | (imm9 << 12) | (rn.index << 5) | rt.index
        }

        let (rn, innerImm, isPreIndex) = try parseMemoryBracket(ops[1], line: line)
        let offset = innerImm ?? 0

        if isPreIndex {
            guard offset >= -256 && offset <= 255 else {
                throw LCARM64AssemblerError.outOfRange(detail: "Pre-index offset \(offset) must be in -256..255.", line: line)
            }
            let imm9 = UInt32(bitPattern: Int32(offset)) & 0x1FF
            return (size << 30) | 0x38000C00 | (opc << 22) | (imm9 << 12) | (rn.index << 5) | rt.index
        }

        // Unsigned scaled immediate
        let scale = Int64(1 << size)
        guard offset >= 0, (offset % scale) == 0 else {
            throw LCARM64AssemblerError.outOfRange(
                detail: "Unsigned immediate offset \(offset) must be non-negative and a multiple of \(scale) (use ldur/stur for negative/unaligned offsets).",
                line: line
            )
        }
        let scaled = offset / scale
        guard scaled <= 0xFFF else {
            throw LCARM64AssemblerError.outOfRange(detail: "Scaled offset exceeds 12-bit unsigned immediate limit.", line: line)
        }
        return (size << 30) | 0x39000000 | (opc << 22) | (UInt32(scaled) << 10) | (rn.index << 5) | rt.index
    }

    private static func encodeLoadStoreUnscaled(mnemonic: String, ops: [String], line: String) throws -> UInt32 {
        try requireCount(ops, 2, line: line)
        let rt = try parseGPR(ops[0], allowSP: false, line: line)
        let isLoad = mnemonic.hasPrefix("ldur")
        let size: UInt32
        switch mnemonic {
        case "ldurb", "sturb":
            guard !rt.is64 else { throw LCARM64AssemblerError.syntaxError(line: line, reason: "\(mnemonic) requires a 32-bit w register.") }
            size = 0
        case "ldurh", "sturh":
            guard !rt.is64 else { throw LCARM64AssemblerError.syntaxError(line: line, reason: "\(mnemonic) requires a 32-bit w register.") }
            size = 1
        default: size = rt.is64 ? 3 : 2
        }
        let opc: UInt32 = isLoad ? 1 : 0
        let (rn, innerImm, isPre) = try parseMemoryBracket(ops[1], line: line)
        guard !isPre else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "\(mnemonic) does not support pre-index '!'.")
        }
        let offset = innerImm ?? 0
        guard offset >= -256 && offset <= 255 else {
            throw LCARM64AssemblerError.outOfRange(detail: "\(mnemonic) offset \(offset) must be in -256..255.", line: line)
        }
        let imm9 = UInt32(bitPattern: Int32(offset)) & 0x1FF
        return (size << 30) | 0x38000000 | (opc << 22) | (imm9 << 12) | (rn.index << 5) | rt.index
    }

    private static func encodeLoadStorePair(mnemonic: String, ops: [String], line: String) throws -> UInt32 {
        guard ops.count == 3 || ops.count == 4 else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "\(mnemonic) expects 2 registers and a memory operand.")
        }
        let rt = try parseGPR(ops[0], allowSP: false, line: line)
        let rt2 = try parseGPR(ops[1], allowSP: false, line: line)
        guard rt.is64 == rt2.is64 else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "\(mnemonic) register width mismatch.")
        }
        let opc: UInt32 = rt.is64 ? 2 : 0
        let lBit: UInt32 = (mnemonic == "ldp") ? 1 : 0
        let scale: Int64 = rt.is64 ? 8 : 4

        let rn: ParsedRegister
        let mode: UInt32
        let offset: Int64
        if ops.count == 4 {
            let (baseReg, innerImm, isPre) = try parseMemoryBracket(ops[2], line: line)
            guard innerImm == nil && !isPre else {
                throw LCARM64AssemblerError.syntaxError(line: line, reason: "Invalid post-index syntax in \(mnemonic).")
            }
            rn = baseReg
            mode = 1 // post-index
            offset = try parseSignedImm64(ops[3], line: line)
        } else {
            let (baseReg, innerImm, isPre) = try parseMemoryBracket(ops[2], line: line)
            rn = baseReg
            mode = isPre ? 3 : 2
            offset = innerImm ?? 0
        }

        guard (offset % scale) == 0 else {
            throw LCARM64AssemblerError.outOfRange(detail: "\(mnemonic) offset \(offset) must be a multiple of \(scale).", line: line)
        }
        let scaled = offset / scale
        guard scaled >= -64 && scaled <= 63 else {
            throw LCARM64AssemblerError.outOfRange(detail: "\(mnemonic) offset \(offset) exceeds signed 7-bit scaled range.", line: line)
        }
        let imm7 = UInt32(bitPattern: Int32(scaled)) & 0x7F
        return (opc << 30) | 0x28000000 | (mode << 23) | (lBit << 22) | (imm7 << 15) | (rt2.index << 10) | (rn.index << 5) | rt.index
    }

    // MARK: - Operand Parsers

    private static func parseGPR(_ token: String, allowSP: Bool = false, allowZR: Bool = true, line: String) throws -> ParsedRegister {
        let lower = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "sp":
            guard allowSP else { throw LCARM64AssemblerError.invalidRegister(token: token, line: line) }
            return ParsedRegister(index: 31, is64: true, isSP: true)
        case "wsp":
            guard allowSP else { throw LCARM64AssemblerError.invalidRegister(token: token, line: line) }
            return ParsedRegister(index: 31, is64: false, isSP: true)
        case "xzr":
            guard allowZR else { throw LCARM64AssemblerError.invalidRegister(token: token, line: line) }
            return ParsedRegister(index: 31, is64: true, isSP: false)
        case "wzr":
            guard allowZR else { throw LCARM64AssemblerError.invalidRegister(token: token, line: line) }
            return ParsedRegister(index: 31, is64: false, isSP: false)
        case "fp":
            return ParsedRegister(index: 29, is64: true, isSP: false)
        case "lr":
            return ParsedRegister(index: 30, is64: true, isSP: false)
        default:
            break
        }
        if lower.hasPrefix("x"), let n = UInt32(lower.dropFirst()), n <= 30 {
            return ParsedRegister(index: n, is64: true, isSP: false)
        }
        if lower.hasPrefix("w"), let n = UInt32(lower.dropFirst()), n <= 30 {
            return ParsedRegister(index: n, is64: false, isSP: false)
        }
        throw LCARM64AssemblerError.invalidRegister(token: token, line: line)
    }

    private static func parseMemoryBracket(
        _ token: String,
        line: String
    ) throws -> (base: ParsedRegister, offset: Int64?, isPreIndex: Bool) {
        var trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        var isPre = false
        if trimmed.hasSuffix("!") {
            isPre = true
            trimmed = String(trimmed.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard trimmed.hasPrefix("[") && trimmed.hasSuffix("]") else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "Expected bracketed memory operand '[xn, #imm]', got '\(token)'.")
        }
        let inner = String(trimmed.dropFirst().dropLast())
        let parts = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count == 1 || parts.count == 2 else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "Malformed memory operand '\(token)'.")
        }
        let base = try parseGPR(parts[0], allowSP: true, allowZR: false, line: line)
        guard base.is64 else {
            throw LCARM64AssemblerError.invalidRegister(token: parts[0], line: line)
        }
        if parts.count == 2 {
            let imm = try parseSignedImm64(parts[1], line: line)
            return (base, imm, isPre)
        }
        return (base, nil, isPre)
    }

    private static func parsePCRelativeOffset(_ token: String, pc: UInt64, line: String) throws -> Int64 {
        var cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix(".") {
            cleaned = String(cleaned.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Relative offset form: starts with '+', '-', or '#'
        if cleaned.hasPrefix("+") || cleaned.hasPrefix("-") || cleaned.hasPrefix("#") {
            return try parseSignedImm64(cleaned, line: line)
        }
        // Absolute address form (e.g. 0x100004020)
        let target = try parseUnsignedImm(cleaned, line: line)
        return Int64(bitPattern: target &- pc)
    }

    private static func parseADRPPageDelta(_ token: String, pc: UInt64, line: String) throws -> Int64 {
        var cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix(".") {
            cleaned = String(cleaned.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if cleaned.hasPrefix("+") || cleaned.hasPrefix("-") || cleaned.hasPrefix("#") {
            let byteDelta = try parseSignedImm64(cleaned, line: line)
            guard (byteDelta & 0xFFF) == 0 else {
                throw LCARM64AssemblerError.outOfRange(detail: "adrp relative offset \(byteDelta) must be 4096-byte page aligned.", line: line)
            }
            return byteDelta >> 12
        }
        let target = try parseUnsignedImm(cleaned, line: line)
        let targetPage = target & ~UInt64(0xFFF)
        let pcPage = pc & ~UInt64(0xFFF)
        return Int64(bitPattern: targetPage &- pcPage) >> 12
    }

    private static func encodeSignedBranchImm(delta: Int64, bits: Int, shift: Int, line: String) throws -> UInt32 {
        let alignMask = Int64((1 << shift) - 1)
        guard (delta & alignMask) == 0 else {
            throw LCARM64AssemblerError.outOfRange(detail: "Branch target offset \(delta) is not \(1 << shift)-byte aligned.", line: line)
        }
        let shifted = delta >> shift
        let minVal = -(Int64(1) << (bits - 1))
        let maxVal = (Int64(1) << (bits - 1)) - 1
        guard shifted >= minVal && shifted <= maxVal else {
            throw LCARM64AssemblerError.outOfRange(detail: "Branch offset \(delta) bytes exceeds signed \(bits)-bit range.", line: line)
        }
        let mask = UInt32((1 << bits) - 1)
        return UInt32(bitPattern: Int32(shifted)) & mask
    }

    private static func parseSignedImm64(_ token: String, line: String) throws -> Int64 {
        var s = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s = String(s.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) }
        var negative = false
        if s.hasPrefix("-") {
            negative = true
            s = String(s.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if s.hasPrefix("+") {
            s = String(s.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if s.hasPrefix("#") { s = String(s.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) }
        s = s.replacingOccurrences(of: "_", with: "")

        let magnitude: UInt64
        if s.hasPrefix("0x") || s.hasPrefix("0X") {
            guard let v = UInt64(s.dropFirst(2), radix: 16) else {
                throw LCARM64AssemblerError.invalidImmediate(token: token, line: line)
            }
            magnitude = v
        } else if s.hasPrefix("0b") || s.hasPrefix("0B") {
            guard let v = UInt64(s.dropFirst(2), radix: 2) else {
                throw LCARM64AssemblerError.invalidImmediate(token: token, line: line)
            }
            magnitude = v
        } else {
            guard let v = UInt64(s, radix: 10) else {
                throw LCARM64AssemblerError.invalidImmediate(token: token, line: line)
            }
            magnitude = v
        }

        if negative {
            if magnitude == UInt64(Int64.max) + 1 { return Int64.min }
            guard magnitude <= UInt64(Int64.max) else {
                throw LCARM64AssemblerError.outOfRange(detail: "Negative immediate \(token) overflows Int64.", line: line)
            }
            return -Int64(magnitude)
        }
        return Int64(bitPattern: magnitude)
    }

    private static func parseUnsignedImm(_ token: String, line: String) throws -> UInt64 {
        var s = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s = String(s.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) }
        if s.hasPrefix("+") { s = String(s.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) }
        s = s.replacingOccurrences(of: "_", with: "")

        if s.hasPrefix("0x") || s.hasPrefix("0X") {
            guard let v = UInt64(s.dropFirst(2), radix: 16) else {
                throw LCARM64AssemblerError.invalidImmediate(token: token, line: line)
            }
            return v
        }
        if s.hasPrefix("0b") || s.hasPrefix("0B") {
            guard let v = UInt64(s.dropFirst(2), radix: 2) else {
                throw LCARM64AssemblerError.invalidImmediate(token: token, line: line)
            }
            return v
        }
        guard let v = UInt64(s, radix: 10) else {
            throw LCARM64AssemblerError.invalidImmediate(token: token, line: line)
        }
        return v
    }

    private static func parseShiftOperand(_ token: String, expectedKind: String, line: String) throws -> UInt32 {
        let parts = token.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard parts.count == 2, parts[0].lowercased() == expectedKind else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "Expected '\(expectedKind) #shift', got '\(token)'.")
        }
        let val = try parseUnsignedImm(parts[1], line: line)
        guard val <= 63 else {
            throw LCARM64AssemblerError.outOfRange(detail: "Shift amount \(val) out of range.", line: line)
        }
        return UInt32(val)
    }

    private static func parseAnyShiftOperand(
        _ token: String,
        allowRor: Bool,
        line: String
    ) throws -> (kind: UInt32, amount: UInt32) {
        let parts = token.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard parts.count == 2 else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "Expected shift operand (e.g. 'lsl #2'), got '\(token)'.")
        }
        let kind: UInt32
        switch parts[0].lowercased() {
        case "lsl": kind = 0
        case "lsr": kind = 1
        case "asr": kind = 2
        case "ror" where allowRor: kind = 3
        default:
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "Unsupported shift kind '\(parts[0])'.")
        }
        let val = try parseUnsignedImm(parts[1], line: line)
        guard val <= 63 else {
            throw LCARM64AssemblerError.outOfRange(detail: "Shift amount \(val) out of range.", line: line)
        }
        return (kind, UInt32(val))
    }

    private static func isNumericLiteral(_ token: String) -> Bool {
        let s = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = s.first else { return false }
        return first.isNumber || first == "-" || first == "+"
    }

    private static func requireCount(_ ops: [String], _ expected: Int, line: String) throws {
        guard ops.count == expected else {
            throw LCARM64AssemblerError.syntaxError(line: line, reason: "Expected \(expected) operand(s), got \(ops.count).")
        }
    }

    /// Encodes an ARM64 logical bitmask immediate (N, immr, imms) if `value` is a valid
    /// repeating power-of-two bitmask pattern of non-trivial contiguous ones.
    private static func encodeBitMaskImmediate(
        _ value: UInt64,
        regSize: Int
    ) -> (n: UInt32, immr: UInt32, imms: UInt32)? {
        let mask: UInt64 = (regSize == 64) ? UInt64.max : 0xFFFF_FFFF
        let val = value & mask
        if val == 0 || val == mask { return nil }

        // Find smallest repeating element size (2, 4, 8, 16, 32, 64)
        var esize = regSize
        while esize > 2 {
            let half = esize / 2
            let halfMask = (UInt64(1) << half) - 1
            if (val & halfMask) == ((val >> half) & halfMask) {
                esize = half
            } else {
                break
            }
        }

        let elemMask: UInt64 = (esize == 64) ? UInt64.max : ((UInt64(1) << esize) - 1)
        let elem = val & elemMask

        // Rotate `elem` left until it is a contiguous run of ones at LSB (i.e. (rot + 1) is power of 2)
        for rot in 0..<esize {
            let rotated: UInt64
            if rot == 0 {
                rotated = elem
            } else {
                rotated = ((elem << rot) | (elem >> (esize - rot))) & elemMask
            }
            // Check if rotated is (2^k - 1) for some k in 1..<esize
            let plusOne = rotated &+ 1
            if rotated != 0 && (rotated & plusOne) == 0 {
                let ones = rotated.nonzeroBitCount
                if ones >= 1 && ones < esize {
                    let n: UInt32 = (esize == 64) ? 1 : 0
                    let immr: UInt32 = UInt32((esize - rot) % esize)
                    let imms: UInt32 = UInt32(((~(esize * 2 - 1)) & 0x3F) | (ones - 1))
                    // Verify via decoder
                    if LCARM64Disassembler.decodeBitMasks(n: n, imms: imms, immr: immr, regSize: regSize) == val {
                        return (n, immr, imms)
                    }
                }
            }
        }
        return nil
    }

    private static func formatWordLEHex(_ word: UInt32) -> String {
        String(
            format: "%02x %02x %02x %02x",
            word & 0xFF,
            (word >> 8) & 0xFF,
            (word >> 16) & 0xFF,
            (word >> 24) & 0xFF
        )
    }
}
