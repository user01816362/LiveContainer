//
//  LCARM64Disassembler+DataAndLoadStore.swift
//  LiveContainerSwiftUI
//
//  ARM64 data-processing-immediate and load/store instruction decoders.
//

import Foundation

extension LCARM64Disassembler {
    // MARK: - Group 3: Data Processing - Immediate

    static func decodeDataProcessingImmediate(
        _ insn: UInt32,
        pc: UInt64
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?)? {
        let op1 = (insn >> 23) & 0x7

        // PC-relative addressing: ADR / ADRP (op1 == 0b000 or 0b001)
        if op1 == 0b000 || op1 == 0b001 {
            let isPage = (insn >> 31) != 0
            let rd = insn & 0x1F
            let immlo = UInt64((insn >> 29) & 0x3)
            let immhi = UInt64((insn >> 5) & 0x7FFFF)
            let imm21 = (immhi << 2) | immlo
            if isPage {
                let delta = signExtend(imm21, bits: 21) << 12
                let pageBase = pc & ~UInt64(0xFFF)
                let target = UInt64(bitPattern: Int64(bitPattern: pageBase) &+ delta)
                return ("adrp", "\(reg64(rd)), \(hexAddr(target))", nil)
            } else {
                let delta = signExtend(imm21, bits: 21)
                let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
                return ("adr", "\(reg64(rd)), \(hexAddr(target))", nil)
            }
        }

        // Add/Subtract (immediate) (op1 == 0b010 or 0b011)
        if op1 == 0b010 || op1 == 0b011 {
            let is64 = (insn >> 31) != 0
            let isSub = ((insn >> 30) & 1) != 0
            let setsFlags = ((insn >> 29) & 1) != 0
            let shift = (insn >> 22) & 0x3
            guard shift <= 1 else { return nil }
            let rawImm = (insn >> 10) & 0xFFF
            let imm = shift == 1 ? (rawImm << 12) : rawImm
            let rn = (insn >> 5) & 0x1F
            let rd = insn & 0x1F
            let rnStr = is64 ? reg64OrSP(rn) : reg32OrWSP(rn)

            if setsFlags && rd == 31 {
                let mn = isSub ? "cmp" : "cmn"
                return (mn, "\(rnStr), \(String(format: "#0x%x", imm))", nil)
            }
            let rdStr = setsFlags
                ? (is64 ? reg64(rd) : reg32(rd))
                : (is64 ? reg64OrSP(rd) : reg32OrWSP(rd))
            // MOV (to/from SP) alias: ADD Rd, Rn, #0 when Rd == SP or Rn == SP
            if !isSub && !setsFlags && imm == 0 && (rd == 31 || rn == 31) {
                return ("mov", "\(rdStr), \(rnStr)", nil)
            }
            let mn = isSub ? (setsFlags ? "subs" : "sub") : (setsFlags ? "adds" : "add")
            return (mn, "\(rdStr), \(rnStr), \(String(format: "#0x%x", imm))", nil)
        }

        // Logical (immediate) (op1 == 0b100)
        if op1 == 0b100 {
            let is64 = (insn >> 31) != 0
            let opc = (insn >> 29) & 0x3
            let n = (insn >> 22) & 0x1
            let immr = (insn >> 16) & 0x3F
            let imms = (insn >> 10) & 0x3F
            let rn = (insn >> 5) & 0x1F
            let rd = insn & 0x1F

            guard let imm = decodeBitMasks(n: n, imms: imms, immr: immr, regSize: is64 ? 64 : 32) else {
                return nil
            }
            let immStr = String(format: "#0x%llx", imm)
            let rnStr = is64 ? reg64(rn) : reg32(rn)

            if opc == 3 && rd == 31 {
                return ("tst", "\(rnStr), \(immStr)", nil)
            }
            let rdStr = (opc == 3)
                ? (is64 ? reg64(rd) : reg32(rd))
                : (is64 ? reg64OrSP(rd) : reg32OrWSP(rd))
            if opc == 1 && rn == 31 {
                return ("mov", "\(rdStr), \(immStr)", nil)
            }
            let mn: String
            switch opc {
            case 0: mn = "and"
            case 1: mn = "orr"
            case 2: mn = "eor"
            default: mn = "ands"
            }
            return (mn, "\(rdStr), \(rnStr), \(immStr)", nil)
        }

        // Move Wide (immediate): MOVN / MOVZ / MOVK (op1 == 0b101)
        if op1 == 0b101 {
            let is64 = (insn >> 31) != 0
            let opc = (insn >> 29) & 0x3
            let hw = (insn >> 21) & 0x3
            if !is64 && hw >= 2 { return nil }
            let imm16 = (insn >> 5) & 0xFFFF
            let rd = insn & 0x1F
            let reg = is64 ? reg64(rd) : reg32(rd)
            let shift = hw * 16

            switch opc {
            case 0: // MOVN
                if shift == 0 && imm16 == 0 {
                    return ("mov", "\(reg), #-1", nil)
                }
                if !(imm16 == 0 && shift != 0) {
                    let inverted: Int64 = is64
                        ? Int64(bitPattern: ~(UInt64(imm16) << shift))
                        : Int64(Int32(bitPattern: ~(UInt32(imm16) << shift)))
                    if inverted < 0 && inverted > -0x10000 {
                        return ("mov", "\(reg), \(formatSignedImm(inverted))", nil)
                    }
                }
                let ops = shift == 0
                    ? String(format: "%@, #0x%x", reg, imm16)
                    : String(format: "%@, #0x%x, lsl #%u", reg, imm16, shift)
                return ("movn", ops, nil)

            case 2: // MOVZ
                if shift == 0 {
                    return ("mov", String(format: "%@, #0x%x", reg, imm16), nil)
                }
                return ("movz", String(format: "%@, #0x%x, lsl #%u", reg, imm16, shift), nil)

            case 3: // MOVK
                let ops = shift == 0
                    ? String(format: "%@, #0x%x", reg, imm16)
                    : String(format: "%@, #0x%x, lsl #%u", reg, imm16, shift)
                return ("movk", ops, nil)

            default:
                return nil
            }
        }

        // Bitfield: SBFM / BFM / UBFM + LSL/LSR/ASR/UXT*/SXT* aliases (op1 == 0b110)
        if op1 == 0b110 {
            let is64 = (insn >> 31) != 0
            let opc = (insn >> 29) & 0x3
            let n = (insn >> 22) & 0x1
            guard (is64 && n == 1) || (!is64 && n == 0) else { return nil }
            let immr = (insn >> 16) & 0x3F
            let imms = (insn >> 10) & 0x3F
            let regSize: UInt32 = is64 ? 64 : 32
            if !is64 && (immr >= 32 || imms >= 32) { return nil }
            let maxBit = regSize - 1
            let rn = (insn >> 5) & 0x1F
            let rd = insn & 0x1F
            let rdStr = is64 ? reg64(rd) : reg32(rd)
            let rnStr = is64 ? reg64(rn) : reg32(rn)

            switch opc {
            case 0: // SBFM
                if imms == maxBit {
                    return ("asr", "\(rdStr), \(rnStr), #\(immr)", nil)
                }
                if immr == 0 && imms == 7 {
                    return ("sxtb", "\(rdStr), \(reg32(rn))", nil)
                }
                if immr == 0 && imms == 15 {
                    return ("sxth", "\(rdStr), \(reg32(rn))", nil)
                }
                if is64 && immr == 0 && imms == 31 {
                    return ("sxtw", "\(rdStr), \(reg32(rn))", nil)
                }
                if imms < immr {
                    return ("sbfiz", "\(rdStr), \(rnStr), #\(regSize - immr), #\(imms + 1)", nil)
                }
                return ("sbfx", "\(rdStr), \(rnStr), #\(immr), #\(imms - immr + 1)", nil)

            case 1: // BFM
                if imms < immr {
                    if rn == 31 {
                        return ("bfc", "\(rdStr), #\(regSize - immr), #\(imms + 1)", nil)
                    }
                    return ("bfi", "\(rdStr), \(rnStr), #\(regSize - immr), #\(imms + 1)", nil)
                }
                return ("bfxil", "\(rdStr), \(rnStr), #\(immr), #\(imms - immr + 1)", nil)

            case 2: // UBFM
                if imms == maxBit {
                    return ("lsr", "\(rdStr), \(rnStr), #\(immr)", nil)
                }
                if imms + 1 == immr {
                    return ("lsl", "\(rdStr), \(rnStr), #\(regSize - immr)", nil)
                }
                if !is64 && immr == 0 && imms == 7 {
                    return ("uxtb", "\(rdStr), \(reg32(rn))", nil)
                }
                if !is64 && immr == 0 && imms == 15 {
                    return ("uxth", "\(rdStr), \(reg32(rn))", nil)
                }
                if imms < immr {
                    return ("ubfiz", "\(rdStr), \(rnStr), #\(regSize - immr), #\(imms + 1)", nil)
                }
                return ("ubfx", "\(rdStr), \(rnStr), #\(immr), #\(imms - immr + 1)", nil)

            default:
                return nil
            }
        }

        // Extract: EXTR / ROR (op1 == 0b111)
        if op1 == 0b111 {
            let is64 = (insn >> 31) != 0
            let op21 = (insn >> 29) & 0x3
            let n = (insn >> 22) & 0x1
            let o0 = (insn >> 21) & 0x1
            guard op21 == 0, o0 == 0, (is64 && n == 1) || (!is64 && n == 0) else { return nil }
            let rm = (insn >> 16) & 0x1F
            let imms = (insn >> 10) & 0x3F
            if !is64 && imms >= 32 { return nil }
            let rn = (insn >> 5) & 0x1F
            let rd = insn & 0x1F
            let rdStr = is64 ? reg64(rd) : reg32(rd)
            let rnStr = is64 ? reg64(rn) : reg32(rn)
            let rmStr = is64 ? reg64(rm) : reg32(rm)
            if rn == rm {
                return ("ror", "\(rdStr), \(rnStr), #\(imms)", nil)
            }
            return ("extr", "\(rdStr), \(rnStr), \(rmStr), #\(imms)", nil)
        }

        return nil
    }

    // MARK: - Group 4: Loads & Stores

    static func decodeLoadStore(
        _ insn: UInt32,
        pc: UInt64
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?)? {
        // 4A. Load/Store Exclusive & Ordered (bits 29..24 == 001000)
        if (insn & 0x3F000000) == 0x08000000 {
            return decodeLoadStoreExclusive(insn)
        }

        // 4B. Load Register (literal) (bits 29..27 == 011, 25..24 == 00)
        if (insn & 0x3B000000) == 0x18000000 {
            let opc = (insn >> 30) & 0x3
            let isSIMD = ((insn >> 26) & 1) != 0
            let delta = signExtend(UInt64((insn >> 5) & 0x7FFFF), bits: 19) << 2
            let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
            let rt = insn & 0x1F
            if isSIMD {
                let reg: String
                switch opc {
                case 0: reg = "s\(rt)"
                case 1: reg = "d\(rt)"
                case 2: reg = "q\(rt)"
                default: return nil
                }
                return ("ldr", "\(reg), \(hexAddr(target))", nil)
            } else {
                switch opc {
                case 0: return ("ldr", "\(reg32(rt)), \(hexAddr(target))", nil)
                case 1: return ("ldr", "\(reg64(rt)), \(hexAddr(target))", nil)
                case 2: return ("ldrsw", "\(reg64(rt)), \(hexAddr(target))", nil)
                case 3: return ("prfm", String(format: "#0x%x, %@", rt, hexAddr(target)), nil)
                default: return nil
                }
            }
        }

        // 4C. Load/Store Pair (bits 29..27 == 101 -> (insn & 0x3A000000) == 0x28000000)
        if (insn & 0x3A000000) == 0x28000000 {
            let opc = (insn >> 30) & 0x3
            let isSIMD = ((insn >> 26) & 1) != 0
            let mode = (insn >> 23) & 0x3 // 0=NP, 1=post, 2=signed-offset, 3=pre
            let isLoad = ((insn >> 22) & 1) != 0
            let rt = insn & 0x1F
            let rn = (insn >> 5) & 0x1F
            let rt2 = (insn >> 10) & 0x1F

            let scale: Int64
            let rt1Str: String
            let rt2Str: String
            let mn: String

            if isSIMD {
                switch opc {
                case 0:
                    scale = 4; rt1Str = "s\(rt)"; rt2Str = "s\(rt2)"
                case 1:
                    scale = 8; rt1Str = "d\(rt)"; rt2Str = "d\(rt2)"
                case 2:
                    scale = 16; rt1Str = "q\(rt)"; rt2Str = "q\(rt2)"
                default:
                    return nil
                }
                mn = mode == 0 ? (isLoad ? "ldnp" : "stnp") : (isLoad ? "ldp" : "stp")
            } else {
                switch opc {
                case 0:
                    scale = 4; rt1Str = reg32(rt); rt2Str = reg32(rt2)
                    mn = mode == 0 ? (isLoad ? "ldnp" : "stnp") : (isLoad ? "ldp" : "stp")
                case 1:
                    guard isLoad, mode != 0 else { return nil }
                    scale = 4; rt1Str = reg64(rt); rt2Str = reg64(rt2)
                    mn = "ldpsw"
                case 2:
                    scale = 8; rt1Str = reg64(rt); rt2Str = reg64(rt2)
                    mn = mode == 0 ? (isLoad ? "ldnp" : "stnp") : (isLoad ? "ldp" : "stp")
                default:
                    return nil
                }
            }

            let imm7 = signExtend(UInt64((insn >> 15) & 0x7F), bits: 7) * scale
            let rnStr = reg64OrSP(rn)
            let addrOps: String
            switch mode {
            case 1:
                addrOps = "[\(rnStr)], \(formatSignedImm(imm7))"
            case 3:
                addrOps = "[\(rnStr), \(formatSignedImm(imm7))]!"
            default:
                addrOps = imm7 == 0 ? "[\(rnStr)]" : "[\(rnStr), \(formatSignedImm(imm7))]"
            }
            return (mn, "\(rt1Str), \(rt2Str), \(addrOps)", nil)
        }

        // 4D. Load/Store Register (unsigned immediate, unscaled, pre/post-index, register offset)
        if (insn & 0x3B000000) == 0x39000000 || (insn & 0x3B000000) == 0x38000000 {
            let isUnsignedImm = ((insn >> 24) & 1) != 0
            let size = (insn >> 30) & 0x3
            let isSIMD = ((insn >> 26) & 1) != 0
            let opc = (insn >> 22) & 0x3
            let rn = (insn >> 5) & 0x1F
            let rt = insn & 0x1F

            guard let (baseMn, unscaledMn, rtStr, scale) = decodeLoadStoreVariant(
                size: size,
                isSIMD: isSIMD,
                opc: opc,
                rt: rt
            ) else {
                return nil
            }
            let rnStr = reg64OrSP(rn)

            if isUnsignedImm {
                let imm = ((insn >> 10) & 0xFFF) << scale
                let addr = imm == 0 ? "[\(rnStr)]" : String(format: "[%@, #0x%x]", rnStr, imm)
                return (baseMn, "\(rtStr), \(addr)", nil)
            }

            let bit21 = (insn >> 21) & 1
            let modeBits = (insn >> 10) & 0x3

            if bit21 == 0 {
                let simm9 = signExtend(UInt64((insn >> 12) & 0x1FF), bits: 9)
                switch modeBits {
                case 0: // Unscaled immediate: LDUR / STUR
                    let addr = simm9 == 0 ? "[\(rnStr)]" : "[\(rnStr), \(formatSignedImm(simm9))]"
                    return (unscaledMn, "\(rtStr), \(addr)", nil)
                case 1: // Post-index
                    return (baseMn, "\(rtStr), [\(rnStr)], \(formatSignedImm(simm9))", nil)
                case 3: // Pre-index
                    return (baseMn, "\(rtStr), [\(rnStr), \(formatSignedImm(simm9))]!", nil)
                default:
                    return nil
                }
            } else if modeBits == 2 {
                // Register offset
                let rm = (insn >> 16) & 0x1F
                let option = (insn >> 13) & 0x7
                let sBit = (insn >> 12) & 1
                let rmIs64 = (option & 1) != 0
                let rmStr = rmIs64 ? reg64(rm) : reg32(rm)
                let extName: String
                switch option {
                case 2: extName = "uxtw"
                case 3: extName = "lsl"
                case 6: extName = "sxtw"
                case 7: extName = "sxtx"
                default: return nil
                }
                if option == 3 && sBit == 0 {
                    return (baseMn, "\(rtStr), [\(rnStr), \(rmStr)]", nil)
                }
                if sBit == 1 && scale > 0 {
                    return (baseMn, "\(rtStr), [\(rnStr), \(rmStr), \(extName) #\(scale)]", nil)
                }
                return (baseMn, "\(rtStr), [\(rnStr), \(rmStr), \(extName)]", nil)
            } else if !isSIMD && modeBits == 0 {
                // LSE Atomics (LDADD / SWP / CAS) when bit21 == 1
                return decodeAtomic(insn)
            }
        }

        return nil
    }

    private static func decodeLoadStoreVariant(
        size: UInt32,
        isSIMD: Bool,
        opc: UInt32,
        rt: UInt32
    ) -> (base: String, unscaled: String, reg: String, scale: UInt32)? {
        if isSIMD {
            let isLoad = (opc & 1) != 0
            let base = isLoad ? "ldr" : "str"
            let unscaled = isLoad ? "ldur" : "stur"
            if (opc & 2) != 0 {
                guard size == 0 else { return nil }
                return (base, unscaled, "q\(rt)", 4)
            }
            switch size {
            case 0: return (base, unscaled, "b\(rt)", 0)
            case 1: return (base, unscaled, "h\(rt)", 1)
            case 2: return (base, unscaled, "s\(rt)", 2)
            case 3: return (base, unscaled, "d\(rt)", 3)
            default: return nil
            }
        } else {
            switch (size, opc) {
            case (0, 0): return ("strb", "sturb", reg32(rt), 0)
            case (0, 1): return ("ldrb", "ldurb", reg32(rt), 0)
            case (0, 2): return ("ldrsb", "ldursb", reg64(rt), 0)
            case (0, 3): return ("ldrsb", "ldursb", reg32(rt), 0)
            case (1, 0): return ("strh", "sturh", reg32(rt), 1)
            case (1, 1): return ("ldrh", "ldurh", reg32(rt), 1)
            case (1, 2): return ("ldrsh", "ldursh", reg64(rt), 1)
            case (1, 3): return ("ldrsh", "ldursh", reg32(rt), 1)
            case (2, 0): return ("str", "stur", reg32(rt), 2)
            case (2, 1): return ("ldr", "ldur", reg32(rt), 2)
            case (2, 2): return ("ldrsw", "ldursw", reg64(rt), 2)
            case (3, 0): return ("str", "stur", reg64(rt), 3)
            case (3, 1): return ("ldr", "ldur", reg64(rt), 3)
            case (3, 2): return ("prfm", "prfum", String(format: "#0x%x", rt), 3)
            default: return nil
            }
        }
    }

    private static func decodeLoadStoreExclusive(
        _ insn: UInt32
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?)? {
        let size = (insn >> 30) & 0x3
        let o2 = (insn >> 23) & 0x1
        let L = (insn >> 22) & 0x1
        let o1 = (insn >> 21) & 0x1
        let rs = (insn >> 16) & 0x1F
        let o0 = (insn >> 15) & 0x1
        let rt2 = (insn >> 10) & 0x1F
        let rn = (insn >> 5) & 0x1F
        let rt = insn & 0x1F
        let rnStr = reg64OrSP(rn)

        // Compare-and-swap (CAS) lives in bits 29..24 == 001000 with o2 == 0, o1 == 1
        if (insn & 0x3FA07C00) == 0x08A07C00 {
            let isA = ((insn >> 22) & 1) != 0
            let isL = ((insn >> 15) & 1) != 0
            let suffix = (isA ? "a" : "") + (isL ? "l" : "")
            let sizeSuf = size == 0 ? "b" : (size == 1 ? "h" : "")
            let rsStr = size == 3 ? reg64(rs) : reg32(rs)
            let rtStr = size == 3 ? reg64(rt) : reg32(rt)
            return ("cas\(suffix)\(sizeSuf)", "\(rsStr), \(rtStr), [\(rnStr)]", nil)
        }

        let sizeSuf: String
        switch size {
        case 0: sizeSuf = "b"
        case 1: sizeSuf = "h"
        default: sizeSuf = ""
        }
        let rtStr = size == 3 ? reg64(rt) : reg32(rt)

        // Load-Acquire / Store-Release (o2 == 1, o1 == 0, o0 == 1)
        if o2 == 1 && o1 == 0 && o0 == 1 {
            let mn = L == 1 ? "ldar\(sizeSuf)" : "stlr\(sizeSuf)"
            return (mn, "\(rtStr), [\(rnStr)]", nil)
        }

        // Load/Store Exclusive single (o2 == 0, o1 == 0)
        if o2 == 0 && o1 == 0 {
            if L == 1 {
                let mn = o0 == 1 ? "ldaxr\(sizeSuf)" : "ldxr\(sizeSuf)"
                return (mn, "\(rtStr), [\(rnStr)]", nil)
            } else {
                let mn = o0 == 1 ? "stlxr\(sizeSuf)" : "stxr\(sizeSuf)"
                return (mn, "\(reg32(rs)), \(rtStr), [\(rnStr)]", nil)
            }
        }

        // Load/Store Exclusive pair (o2 == 0, o1 == 1, size >= 2)
        if o2 == 0 && o1 == 1 && size >= 2 {
            let rt2Str = size == 3 ? reg64(rt2) : reg32(rt2)
            if L == 1 {
                let mn = o0 == 1 ? "ldaxp" : "ldxp"
                return (mn, "\(rtStr), \(rt2Str), [\(rnStr)]", nil)
            } else {
                let mn = o0 == 1 ? "stlxp" : "stxp"
                return (mn, "\(reg32(rs)), \(rtStr), \(rt2Str), [\(rnStr)]", nil)
            }
        }

        return nil
    }

    private static func decodeAtomic(
        _ insn: UInt32
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?)? {
        let size = (insn >> 30) & 3
        let a = ((insn >> 23) & 1) != 0
        let r = ((insn >> 22) & 1) != 0
        let rs = (insn >> 16) & 0x1F
        let opc = (insn >> 12) & 0x7
        let rn = (insn >> 5) & 0x1F
        let rt = insn & 0x1F
        let is64 = (size == 3)
        let rsStr = is64 ? reg64(rs) : reg32(rs)
        let rtStr = is64 ? reg64(rt) : reg32(rt)
        let rnStr = reg64OrSP(rn)
        let al = (a ? "a" : "") + (r ? "l" : "")
        let szSuf = size == 0 ? "b" : (size == 1 ? "h" : "")

        if (insn & 0x3F20FC00) == 0x38208000 {
            return ("swp\(al)\(szSuf)", "\(rsStr), \(rtStr), [\(rnStr)]", nil)
        }
        guard (insn & 0x3F208C00) == 0x38200000 else { return nil }
        let baseOps = ["add", "clr", "eor", "set", "smax", "smin", "umax", "umin"]
        let base = baseOps[Int(opc)]
        if rt == 31 && !a {
            return ("st\(base)\(r ? "l" : "")\(szSuf)", "\(rsStr), [\(rnStr)]", nil)
        }
        return ("ld\(base)\(al)\(szSuf)", "\(rsStr), \(rtStr), [\(rnStr)]", nil)
    }
}
