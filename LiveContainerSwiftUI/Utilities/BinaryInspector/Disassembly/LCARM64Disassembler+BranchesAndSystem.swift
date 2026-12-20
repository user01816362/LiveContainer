//
//  LCARM64Disassembler+BranchesAndSystem.swift
//  LiveContainerSwiftUI
//
//  ARM64 exact/PAC/system, branch/exception, data-processing-register,
//  floating-point/SIMD decoders, and low-level ARM64 bit helpers.
//

import Foundation

extension LCARM64Disassembler {
    // MARK: - Group 1: Exact System, Hints & PAC

    static func decodeExactInstruction(
        _ insn: UInt32
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?)? {
        switch insn {
        case 0xD503201F: return ("nop", "", nil)
        case 0xD503203F: return ("yield", "", nil)
        case 0xD503205F: return ("wfe", "", nil)
        case 0xD503207F: return ("wfi", "", nil)
        case 0xD503209F: return ("sev", "", nil)
        case 0xD50320BF: return ("sevl", "", nil)
        case 0xD50320DF: return ("dgh", "", nil)
        case 0xD50320FF: return ("xpaclri", "", nil)
        case 0xD503211F: return ("pacia1716", "", nil)
        case 0xD503215F: return ("pacib1716", "", nil)
        case 0xD503219F: return ("autia1716", "", nil)
        case 0xD50321DF: return ("autib1716", "", nil)
        case 0xD503221F: return ("esb", "", nil)
        case 0xD503223F: return ("psb", "csync", nil)
        case 0xD503229F: return ("csdb", "", nil)
        case 0xD503231F: return ("paciaz", "", nil)
        case 0xD503233F: return ("paciasp", "", nil)
        case 0xD503235F: return ("pacibz", "", nil)
        case 0xD503237F: return ("pacibsp", "", nil)
        case 0xD503239F: return ("autiaz", "", nil)
        case 0xD50323BF: return ("autiasp", "", nil)
        case 0xD50323DF: return ("autibz", "", nil)
        case 0xD50323FF: return ("autibsp", "", nil)
        case 0xD503241F: return ("bti", "", nil)
        case 0xD503245F: return ("bti", "c", nil)
        case 0xD503249F: return ("bti", "j", nil)
        case 0xD50324DF: return ("bti", "jc", nil)
        case 0xD65F03C0: return ("ret", "", nil)
        case 0xD65F0BFF: return ("retaa", "", nil)
        case 0xD65F0FFF: return ("retab", "", nil)
        case 0xD69F03E0: return ("eret", "", nil)
        case 0xD6BF03E0: return ("drps", "", nil)
        default: return nil
        }
    }

    // MARK: - Group 2: Branches, Exceptions & System

    static func decodeBranchExceptionSystem(
        _ insn: UInt32,
        pc: UInt64
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?)? {
        // Unconditional branch immediate: B / BL
        let top6 = insn & 0xFC000000
        if top6 == 0x14000000 || top6 == 0x94000000 {
            let mn = (top6 == 0x94000000) ? "bl" : "b"
            let delta = signExtend(UInt64(insn & 0x03FFFFFF), bits: 26) << 2
            let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
            return (mn, hexAddr(target), target)
        }

        // Conditional branch immediate: B.<cond>
        if (insn & 0xFF000010) == 0x54000000 {
            let cond = conditionCodes[Int(insn & 0xF)]
            let delta = signExtend(UInt64((insn >> 5) & 0x7FFFF), bits: 19) << 2
            let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
            return ("b.\(cond)", hexAddr(target), target)
        }

        // Compare and branch: CBZ / CBNZ
        let cbOp = insn & 0x7F000000
        if cbOp == 0x34000000 || cbOp == 0x35000000 {
            let is64 = (insn >> 31) != 0
            let mn = (cbOp == 0x35000000) ? "cbnz" : "cbz"
            let rt = insn & 0x1F
            let delta = signExtend(UInt64((insn >> 5) & 0x7FFFF), bits: 19) << 2
            let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
            let reg = is64 ? reg64(rt) : reg32(rt)
            return (mn, "\(reg), \(hexAddr(target))", target)
        }

        // Test bit and branch: TBZ / TBNZ
        if cbOp == 0x36000000 || cbOp == 0x37000000 {
            let mn = (cbOp == 0x37000000) ? "tbnz" : "tbz"
            let rt = insn & 0x1F
            let bit = ((insn >> 31) << 5) | ((insn >> 19) & 0x1F)
            let delta = signExtend(UInt64((insn >> 5) & 0x3FFF), bits: 14) << 2
            let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
            let reg = bit >= 32 ? reg64(rt) : reg32(rt)
            return (mn, "\(reg), #\(bit), \(hexAddr(target))", target)
        }

        // Unconditional branch register & PAC branches
        if (insn & 0xFE000000) == 0xD6000000 {
            let rn = (insn >> 5) & 0x1F
            let rm = insn & 0x1F
            switch insn & 0xFFFFFC1F {
            case 0xD61F0000: return ("br", reg64(rn), nil)
            case 0xD63F0000: return ("blr", reg64(rn), nil)
            case 0xD65F0000: return ("ret", reg64(rn), nil)
            case 0xD61F081F: return ("braaz", reg64(rn), nil)
            case 0xD61F0C1F: return ("brabz", reg64(rn), nil)
            case 0xD63F081F: return ("blraaz", reg64(rn), nil)
            case 0xD63F0C1F: return ("blrabz", reg64(rn), nil)
            default: break
            }
            switch insn & 0xFFFFFC00 {
            case 0xD71F0800: return ("braa", "\(reg64(rn)), \(reg64OrSP(rm))", nil)
            case 0xD71F0C00: return ("brab", "\(reg64(rn)), \(reg64OrSP(rm))", nil)
            case 0xD73F0800: return ("blraa", "\(reg64(rn)), \(reg64OrSP(rm))", nil)
            case 0xD73F0C00: return ("blrab", "\(reg64(rn)), \(reg64OrSP(rm))", nil)
            default: break
            }
        }

        // Exception generation: SVC / HVC / SMC / BRK / HLT
        if (insn & 0xFF000000) == 0xD4000000 {
            let imm16 = (insn >> 5) & 0xFFFF
            let opc = (insn >> 21) & 0x7
            let ll = insn & 0x3
            if opc == 0 && ll == 1 { return ("svc", String(format: "#0x%x", imm16), nil) }
            if opc == 0 && ll == 2 { return ("hvc", String(format: "#0x%x", imm16), nil) }
            if opc == 0 && ll == 3 { return ("smc", String(format: "#0x%x", imm16), nil) }
            if opc == 1 && ll == 0 { return ("brk", String(format: "#0x%x", imm16), nil) }
            if opc == 2 && ll == 0 { return ("hlt", String(format: "#0x%x", imm16), nil) }
        }

        // System instructions: HINT, barriers, MRS, MSR
        if (insn & 0xFFC00000) == 0xD5000000 {
            if (insn & 0xFFFFF01F) == 0xD503201F {
                let imm7 = (insn >> 5) & 0x7F
                return ("hint", String(format: "#0x%x", imm7), nil)
            }
            if (insn & 0xFFFFF01F) == 0xD503301F {
                let crm = (insn >> 8) & 0xF
                let op2 = (insn >> 5) & 0x7
                let dom = barrierDomains[crm] ?? String(format: "#0x%x", crm)
                switch op2 {
                case 2: return ("clrex", crm == 0xF ? "" : String(format: "#0x%x", crm), nil)
                case 4: return ("dsb", dom, nil)
                case 5: return ("dmb", dom, nil)
                case 6: return ("isb", crm == 0xF ? "" : dom, nil)
                default: break
                }
            }
            // MRS (L == 1: 0xD5300000) / MSR (L == 0: 0xD5100000)
            let isMRS = (insn & 0xFFF00000) == 0xD5300000
            let isMSR = (insn & 0xFFF00000) == 0xD5100000
            if isMRS || isMSR {
                let rt = insn & 0x1F
                let op0Sys = 2 + ((insn >> 19) & 1)
                let op1 = (insn >> 16) & 7
                let crn = (insn >> 12) & 0xF
                let crm = (insn >> 8) & 0xF
                let op2 = (insn >> 5) & 7
                let sysReg = formatSystemRegister(op0: op0Sys, op1: op1, crn: crn, crm: crm, op2: op2)
                if isMRS {
                    return ("mrs", "\(reg64(rt)), \(sysReg)", nil)
                } else {
                    return ("msr", "\(sysReg), \(reg64(rt))", nil)
                }
            }
        }

        return nil
    }

    // MARK: - Group 5: Data Processing - Register

    static func decodeDataProcessingRegister(
        _ insn: UInt32
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?)? {
        let is64 = (insn >> 31) != 0
        let op0 = (insn >> 30) & 1
        let op1 = (insn >> 28) & 1
        let op2 = (insn >> 21) & 0xF
        let rd = insn & 0x1F
        let rn = (insn >> 5) & 0x1F
        let rm = (insn >> 16) & 0x1F

        // Logical (shifted register): op1 == 0 && (op2 & 0b1000) == 0
        if op1 == 0 && (op2 & 0b1000) == 0 {
            let opc = (insn >> 29) & 0x3
            let shift = (insn >> 22) & 0x3
            let nBit = (insn >> 21) & 0x1
            let imm6 = (insn >> 10) & 0x3F
            if !is64 && imm6 >= 32 { return nil }

            let rdStr = is64 ? reg64(rd) : reg32(rd)
            let rnStr = is64 ? reg64(rn) : reg32(rn)
            let rmStr = is64 ? reg64(rm) : reg32(rm)
            let shiftSuffix = imm6 == 0 ? "" : ", \(shiftNames[Int(shift)]) #\(imm6)"

            // Aliases
            if opc == 1 && nBit == 0 && rn == 31 && shift == 0 && imm6 == 0 {
                return ("mov", "\(rdStr), \(rmStr)", nil)
            }
            if opc == 1 && nBit == 1 && rn == 31 {
                return ("mvn", "\(rdStr), \(rmStr)\(shiftSuffix)", nil)
            }
            if opc == 3 && nBit == 0 && rd == 31 {
                return ("tst", "\(rnStr), \(rmStr)\(shiftSuffix)", nil)
            }

            let mn: String
            switch (opc, nBit) {
            case (0, 0): mn = "and"
            case (0, 1): mn = "bic"
            case (1, 0): mn = "orr"
            case (1, 1): mn = "orn"
            case (2, 0): mn = "eor"
            case (2, 1): mn = "eon"
            case (3, 0): mn = "ands"
            default: mn = "bics"
            }
            return (mn, "\(rdStr), \(rnStr), \(rmStr)\(shiftSuffix)", nil)
        }

        // Add/Subtract (shifted register): op1 == 0 && (op2 & 0b1001) == 0b1000
        if op1 == 0 && (op2 & 0b1001) == 0b1000 {
            let isSub = op0 != 0
            let setsFlags = ((insn >> 29) & 1) != 0
            let shift = (insn >> 22) & 0x3
            guard shift != 3 else { return nil }
            let imm6 = (insn >> 10) & 0x3F
            if !is64 && imm6 >= 32 { return nil }

            let rdStr = is64 ? reg64(rd) : reg32(rd)
            let rnStr = is64 ? reg64(rn) : reg32(rn)
            let rmStr = is64 ? reg64(rm) : reg32(rm)
            let shiftSuffix = imm6 == 0 ? "" : ", \(shiftNames[Int(shift)]) #\(imm6)"

            if setsFlags && rd == 31 {
                let mn = isSub ? "cmp" : "cmn"
                return (mn, "\(rnStr), \(rmStr)\(shiftSuffix)", nil)
            }
            if isSub && rn == 31 {
                let mn = setsFlags ? "negs" : "neg"
                return (mn, "\(rdStr), \(rmStr)\(shiftSuffix)", nil)
            }
            let mn = isSub ? (setsFlags ? "subs" : "sub") : (setsFlags ? "adds" : "add")
            return (mn, "\(rdStr), \(rnStr), \(rmStr)\(shiftSuffix)", nil)
        }

        // Add/Subtract (extended register): op1 == 0 && (op2 & 0b1001) == 0b1001
        if op1 == 0 && (op2 & 0b1001) == 0b1001 {
            let isSub = op0 != 0
            let setsFlags = ((insn >> 29) & 1) != 0
            let opt = (insn >> 22) & 0x3
            guard opt == 0 else { return nil }
            let option = Int((insn >> 13) & 0x7)
            let imm3 = (insn >> 10) & 0x7
            guard imm3 <= 4 else { return nil }

            let rnStr = is64 ? reg64OrSP(rn) : reg32OrWSP(rn)
            let rmIs64 = is64 && (option == 3 || option == 7)
            let rmStr = rmIs64 ? reg64(rm) : reg32(rm)
            let extName = extendNames[option]
            let extSuffix = imm3 == 0 ? ", \(extName)" : ", \(extName) #\(imm3)"

            if setsFlags && rd == 31 {
                let mn = isSub ? "cmp" : "cmn"
                return (mn, "\(rnStr), \(rmStr)\(extSuffix)", nil)
            }
            let rdStr = setsFlags
                ? (is64 ? reg64(rd) : reg32(rd))
                : (is64 ? reg64OrSP(rd) : reg32OrWSP(rd))
            let mn = isSub ? (setsFlags ? "subs" : "sub") : (setsFlags ? "adds" : "add")
            return (mn, "\(rdStr), \(rnStr), \(rmStr)\(extSuffix)", nil)
        }

        // Add/Subtract (with carry): op1 == 1 && op2 == 0b0000
        if op1 == 1 && op2 == 0b0000 && ((insn >> 10) & 0x3F) == 0 {
            let isSub = op0 != 0
            let setsFlags = ((insn >> 29) & 1) != 0
            let rdStr = is64 ? reg64(rd) : reg32(rd)
            let rnStr = is64 ? reg64(rn) : reg32(rn)
            let rmStr = is64 ? reg64(rm) : reg32(rm)
            if isSub && rn == 31 {
                return (setsFlags ? "ngcs" : "ngc", "\(rdStr), \(rmStr)", nil)
            }
            let mn = isSub ? (setsFlags ? "sbcs" : "sbc") : (setsFlags ? "adcs" : "adc")
            return (mn, "\(rdStr), \(rnStr), \(rmStr)", nil)
        }

        // Conditional compare (register / immediate): op1 == 1 && op2 == 0b0010
        if op1 == 1 && op2 == 0b0010 && ((insn >> 10) & 1) == 0 && ((insn >> 4) & 1) == 0 {
            let isSub = op0 != 0
            let isImm = ((insn >> 11) & 1) != 0
            let cond = conditionCodes[Int((insn >> 12) & 0xF)]
            let nzcv = insn & 0xF
            let rnStr = is64 ? reg64(rn) : reg32(rn)
            let mn = isSub ? "ccmp" : "ccmn"
            let second = isImm ? String(format: "#0x%x", rm) : (is64 ? reg64(rm) : reg32(rm))
            return (mn, "\(rnStr), \(second), #\(nzcv), \(cond)", nil)
        }

        // Conditional select: op1 == 1 && op2 == 0b0100
        if op1 == 1 && op2 == 0b0100 && ((insn >> 11) & 1) == 0 {
            let opBit = (insn >> 30) & 1
            let op2Bit = (insn >> 10) & 1
            let condIdx = Int((insn >> 12) & 0xF)
            let cond = conditionCodes[condIdx]
            let invCond = conditionCodes[condIdx ^ 1]
            let rdStr = is64 ? reg64(rd) : reg32(rd)
            let rnStr = is64 ? reg64(rn) : reg32(rn)
            let rmStr = is64 ? reg64(rm) : reg32(rm)

            if opBit == 0 && op2Bit == 1 && rn == 31 && rm == 31 && condIdx < 14 {
                return ("cset", "\(rdStr), \(invCond)", nil)
            }
            if opBit == 1 && op2Bit == 0 && rn == 31 && rm == 31 && condIdx < 14 {
                return ("csetm", "\(rdStr), \(invCond)", nil)
            }
            if opBit == 0 && op2Bit == 1 && rn == rm && rn != 31 && condIdx < 14 {
                return ("cinc", "\(rdStr), \(rnStr), \(invCond)", nil)
            }
            if opBit == 1 && op2Bit == 0 && rn == rm && rn != 31 && condIdx < 14 {
                return ("cinv", "\(rdStr), \(rnStr), \(invCond)", nil)
            }
            if opBit == 1 && op2Bit == 1 && rn == rm && rn != 31 && condIdx < 14 {
                return ("cneg", "\(rdStr), \(rnStr), \(invCond)", nil)
            }
            let mn: String
            switch (opBit, op2Bit) {
            case (0, 0): mn = "csel"
            case (0, 1): mn = "csinc"
            case (1, 0): mn = "csinv"
            default: mn = "csneg"
            }
            return (mn, "\(rdStr), \(rnStr), \(rmStr), \(cond)", nil)
        }

        // Data processing (2-source & 1-source & PAC): op1 == 1 && op2 == 0b0110
        if op1 == 1 && op2 == 0b0110 {
            let sBit = (insn >> 29) & 1
            guard sBit == 0 else { return nil }
            let opcode = (insn >> 10) & 0x3F
            let rdStr = is64 ? reg64(rd) : reg32(rd)
            let rnStr = is64 ? reg64(rn) : reg32(rn)
            let rmStr = is64 ? reg64(rm) : reg32(rm)

            if op0 == 0 {
                // 2-source
                switch opcode {
                case 0x02: return ("udiv", "\(rdStr), \(rnStr), \(rmStr)", nil)
                case 0x03: return ("sdiv", "\(rdStr), \(rnStr), \(rmStr)", nil)
                case 0x08: return ("lsl", "\(rdStr), \(rnStr), \(rmStr)", nil)
                case 0x09: return ("lsr", "\(rdStr), \(rnStr), \(rmStr)", nil)
                case 0x0A: return ("asr", "\(rdStr), \(rnStr), \(rmStr)", nil)
                case 0x0B: return ("ror", "\(rdStr), \(rnStr), \(rmStr)", nil)
                default: return nil
                }
            } else {
                // 1-source & ARMv8.3 PAC
                let op2Field = (insn >> 16) & 0x1F
                if op2Field == 0 {
                    switch opcode {
                    case 0x00: return ("rbit", "\(rdStr), \(rnStr)", nil)
                    case 0x01: return ("rev16", "\(rdStr), \(rnStr)", nil)
                    case 0x02: return (is64 ? "rev32" : "rev", "\(rdStr), \(rnStr)", nil)
                    case 0x03 where is64: return ("rev", "\(rdStr), \(rnStr)", nil)
                    case 0x04: return ("clz", "\(rdStr), \(rnStr)", nil)
                    case 0x05: return ("cls", "\(rdStr), \(rnStr)", nil)
                    default: return nil
                    }
                } else if is64 && op2Field == 1 {
                    if opcode == 0x10 && rn == 31 { return ("xpaci", reg64(rd), nil) }
                    if opcode == 0x11 && rn == 31 { return ("xpacd", reg64(rd), nil) }
                    if (opcode & 0x30) == 0 {
                        let zBit = (opcode >> 3) & 1
                        let keyOp = opcode & 7
                        if zBit == 0 {
                            let names = ["pacia", "pacib", "pacda", "pacdb", "autia", "autib", "autda", "autdb"]
                            return (names[Int(keyOp)], "\(reg64(rd)), \(reg64OrSP(rn))", nil)
                        } else if rn == 31 {
                            let zNames = ["paciza", "pacizb", "pacdza", "pacdzb", "autiza", "autizb", "autdza", "autdzb"]
                            return (zNames[Int(keyOp)], reg64(rd), nil)
                        }
                    }
                }
            }
        }

        // Data processing (3-source): MADD / MSUB / MUL / SMULL / UMULL / SMULH / UMULH
        if op1 == 1 && (op2 & 0b1000) != 0 {
            let op31 = (insn >> 21) & 0x7
            let o0 = (insn >> 15) & 0x1
            let ra = (insn >> 10) & 0x1F
            let rdStr = is64 ? reg64(rd) : reg32(rd)
            let rnStr = is64 ? reg64(rn) : reg32(rn)
            let rmStr = is64 ? reg64(rm) : reg32(rm)
            let raStr = is64 ? reg64(ra) : reg32(ra)

            switch (op31, o0) {
            case (0, 0):
                if ra == 31 { return ("mul", "\(rdStr), \(rnStr), \(rmStr)", nil) }
                return ("madd", "\(rdStr), \(rnStr), \(rmStr), \(raStr)", nil)
            case (0, 1):
                if ra == 31 { return ("mneg", "\(rdStr), \(rnStr), \(rmStr)", nil) }
                return ("msub", "\(rdStr), \(rnStr), \(rmStr), \(raStr)", nil)
            case (1, 0) where is64:
                if ra == 31 { return ("smull", "\(reg64(rd)), \(reg32(rn)), \(reg32(rm))", nil) }
                return ("smaddl", "\(reg64(rd)), \(reg32(rn)), \(reg32(rm)), \(reg64(ra))", nil)
            case (1, 1) where is64:
                if ra == 31 { return ("smnegl", "\(reg64(rd)), \(reg32(rn)), \(reg32(rm))", nil) }
                return ("smsubl", "\(reg64(rd)), \(reg32(rn)), \(reg32(rm)), \(reg64(ra))", nil)
            case (2, 0) where is64:
                return ("smulh", "\(reg64(rd)), \(reg64(rn)), \(reg64(rm))", nil)
            case (5, 0) where is64:
                if ra == 31 { return ("umull", "\(reg64(rd)), \(reg32(rn)), \(reg32(rm))", nil) }
                return ("umaddl", "\(reg64(rd)), \(reg32(rn)), \(reg32(rm)), \(reg64(ra))", nil)
            case (5, 1) where is64:
                if ra == 31 { return ("umnegl", "\(reg64(rd)), \(reg32(rn)), \(reg32(rm))", nil) }
                return ("umsubl", "\(reg64(rd)), \(reg32(rn)), \(reg32(rm)), \(reg64(ra))", nil)
            case (6, 0) where is64:
                return ("umulh", "\(reg64(rd)), \(reg64(rn)), \(reg64(rm))", nil)
            default:
                return nil
            }
        }

        return nil
    }

    // MARK: - Group 6: Scalar Floating-Point & Common SIMD

    static func decodeFloatingPointAndSIMD(
        _ insn: UInt32
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?)? {
        // Common SIMD vector zero/move idioms emitted by Clang/Swift
        // MOV Vd.16b, Vn.16b (ORR Vd.16b, Vn.16b, Vn.16b)
        if (insn & 0xBFE0FC00) == 0x0EA01C00 {
            let q = ((insn >> 30) & 1) != 0
            let rm = (insn >> 16) & 0x1F
            let rn = (insn >> 5) & 0x1F
            let rd = insn & 0x1F
            let arr = q ? "16b" : "8b"
            if rn == rm {
                return ("mov", "v\(rd).\(arr), v\(rn).\(arr)", nil)
            }
            return ("orr", "v\(rd).\(arr), v\(rn).\(arr), v\(rm).\(arr)", nil)
        }
        // MOVI Vd.2d / 16b, #0
        if (insn & 0xBFFFFC00) == 0x2F00E400 {
            let q = ((insn >> 30) & 1) != 0
            let rd = insn & 0x1F
            return ("movi", q ? "v\(rd).2d, #0x0" : "d\(rd), #0x0", nil)
        }

        // FP data-processing (3-source): FMADD / FMSUB / FNMADD / FNMSUB (bits 31..24 == 00011111)
        if (insn & 0xFF000000) == 0x1F000000 {
            let ftype3 = (insn >> 22) & 3
            if ftype3 != 2 {
                let fp3 = ftype3 == 0 ? "s" : (ftype3 == 1 ? "d" : "h")
                let o1 = (insn >> 21) & 1
                let o0 = (insn >> 15) & 1
                let rm3 = (insn >> 16) & 0x1F
                let ra3 = (insn >> 10) & 0x1F
                let rn3 = (insn >> 5) & 0x1F
                let rd3 = insn & 0x1F
                let mn: String
                switch (o1, o0) {
                case (0, 0): mn = "fmadd"
                case (0, 1): mn = "fmsub"
                case (1, 0): mn = "fnmadd"
                default: mn = "fnmsub"
                }
                return (mn, "\(fp3)\(rd3), \(fp3)\(rn3), \(fp3)\(rm3), \(fp3)\(ra3)", nil)
            }
        }

        // Scalar Floating-Point instructions: bits 28..24 == 11110, bit 30 == 0
        guard (insn & 0x5F000000) == 0x1E000000 else { return nil }

        let sf = (insn >> 31) & 1
        let sBit = (insn >> 29) & 1
        guard sBit == 0 else { return nil }
        let ftype = (insn >> 22) & 3
        let fpPrefix: String
        switch ftype {
        case 0: fpPrefix = "s"
        case 1: fpPrefix = "d"
        case 3: fpPrefix = "h"
        default: fpPrefix = "d"
        }

        let rd = insn & 0x1F
        let rn = (insn >> 5) & 0x1F
        let rm = (insn >> 16) & 0x1F
        let bit21 = (insn >> 21) & 1

        if bit21 == 1 {
            // Conversion between FP and integer / FMOV GPR <-> FP: bits 15..10 == 000000
            if (insn & 0x0000FC00) == 0 {
                let rmode = (insn >> 19) & 3
                let opcode = (insn >> 16) & 7
                let gprD = sf == 1 ? reg64(rd) : reg32(rd)
                let gprN = sf == 1 ? reg64(rn) : reg32(rn)
                let fpD = "\(fpPrefix)\(rd)"
                let fpN = "\(fpPrefix)\(rn)"

                switch (rmode, opcode) {
                case (0, 2): return ("scvtf", "\(fpD), \(gprN)", nil)
                case (0, 3): return ("ucvtf", "\(fpD), \(gprN)", nil)
                case (3, 0): return ("fcvtzs", "\(gprD), \(fpN)", nil)
                case (3, 1): return ("fcvtzu", "\(gprD), \(fpN)", nil)
                case (0, 0): return ("fcvtns", "\(gprD), \(fpN)", nil)
                case (0, 1): return ("fcvtnu", "\(gprD), \(fpN)", nil)
                case (0, 4): return ("fcvtas", "\(gprD), \(fpN)", nil)
                case (0, 5): return ("fcvtau", "\(gprD), \(fpN)", nil)
                case (1, 0): return ("fcvtps", "\(gprD), \(fpN)", nil)
                case (2, 0): return ("fcvtms", "\(gprD), \(fpN)", nil)
                case (0, 6): return ("fmov", "\(gprD), \(fpN)", nil)
                case (0, 7): return ("fmov", "\(fpD), \(gprN)", nil)
                case (1, 6) where ftype == 2 && sf == 1:
                    return ("fmov", "\(reg64(rd)), v\(rn).d[1]", nil)
                case (1, 7) where ftype == 2 && sf == 1:
                    return ("fmov", "v\(rd).d[1], \(reg64(rn))", nil)
                default:
                    return nil
                }
            }

            guard sf == 0, ftype != 2 else { return nil }
            let lowBits = (insn >> 10) & 0x3

            // FP data-processing (2-source): bits 11..10 == 10
            if lowBits == 2 {
                let opcode = (insn >> 12) & 0xF
                let mn: String
                switch opcode {
                case 0: mn = "fmul"
                case 1: mn = "fdiv"
                case 2: mn = "fadd"
                case 3: mn = "fsub"
                case 4: mn = "fmax"
                case 5: mn = "fmin"
                case 6: mn = "fmaxnm"
                case 7: mn = "fminnm"
                case 8: mn = "fnmul"
                default: return nil
                }
                return (mn, "\(fpPrefix)\(rd), \(fpPrefix)\(rn), \(fpPrefix)\(rm)", nil)
            }

            // FP conditional select: bits 11..10 == 11
            if lowBits == 3 {
                let cond = conditionCodes[Int((insn >> 12) & 0xF)]
                return ("fcsel", "\(fpPrefix)\(rd), \(fpPrefix)\(rn), \(fpPrefix)\(rm), \(cond)", nil)
            }

            // FP compare: bits 13..10 == 1000
            if (insn & 0x00003C00) == 0x00002000 && (insn & 0x7) == 0 {
                let opc = (insn >> 3) & 0x3
                let mn = (opc & 2) != 0 ? "fcmpe" : "fcmp"
                let rhs = (opc & 1) != 0 ? "#0.0" : "\(fpPrefix)\(rm)"
                return (mn, "\(fpPrefix)\(rn), \(rhs)", nil)
            }

            // FP immediate move: bits 12..10 == 100, rn == 0
            if (insn & 0x00001FE0) == 0x00001000 {
                let imm8 = (insn >> 13) & 0xFF
                let val = decodeFPImm8(imm8)
                return ("fmov", String(format: "%@%u, #%g", fpPrefix, rd, val), nil)
            }

            // FP data-processing (1-source): bits 14..10 == 10000
            if (insn & 0x00007C00) == 0x00004000 {
                let opcode = (insn >> 15) & 0x3F
                switch opcode {
                case 0x00: return ("fmov", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x01: return ("fabs", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x02: return ("fneg", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x03: return ("fsqrt", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x04: return ("fcvt", "s\(rd), \(fpPrefix)\(rn)", nil)
                case 0x05: return ("fcvt", "d\(rd), \(fpPrefix)\(rn)", nil)
                case 0x07: return ("fcvt", "h\(rd), \(fpPrefix)\(rn)", nil)
                case 0x08: return ("frintn", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x09: return ("frintp", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x0A: return ("frintm", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x0B: return ("frintz", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x0C: return ("frinta", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x0E: return ("frintx", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x0F: return ("frinti", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                default: return nil
                }
            }
        }

        return nil
    }

    // MARK: - Low-Level ARM64 Bit Helpers

    static func decodeBitMasks(n: UInt32, imms: UInt32, immr: UInt32, regSize: Int) -> UInt64? {
        if regSize == 32 && n != 0 { return nil }
        let combined = (n << 6) | (~imms & 0x3F)
        let len = 31 - combined.leadingZeroBitCount
        guard len >= 1 else { return nil }
        let esize = 1 << len
        guard esize <= regSize else { return nil }
        let levels = UInt32(esize - 1)
        let s = imms & levels
        let r = immr & levels
        if s == levels { return nil }

        let onesCount = Int(s + 1)
        let elemMask: UInt64 = (esize == 64) ? UInt64.max : ((UInt64(1) << esize) - 1)
        let welem: UInt64 = (onesCount == 64) ? UInt64.max : ((UInt64(1) << onesCount) - 1)
        let rot: UInt64
        if r == 0 {
            rot = welem
        } else {
            let rInt = Int(r)
            rot = ((welem >> rInt) | (welem << (esize - rInt))) & elemMask
        }

        var result: UInt64 = 0
        var bit = 0
        while bit < regSize {
            result |= (rot << bit)
            bit += esize
        }
        return result
    }

    private static func decodeFPImm8(_ imm8: UInt32) -> Double {
        let sign = ((imm8 >> 7) & 1) != 0 ? -1.0 : 1.0
        let expBits = Int((imm8 >> 4) & 0x7)
        let exp = ((expBits ^ 0x4) - 4) // range -3..4
        let frac = Double(imm8 & 0xF) / 16.0
        return sign * (1.0 + frac) * pow(2.0, Double(exp))
    }

    private static func formatSystemRegister(
        op0: UInt32,
        op1: UInt32,
        crn: UInt32,
        crm: UInt32,
        op2: UInt32
    ) -> String {
        switch (op0, op1, crn, crm, op2) {
        case (3, 3, 13, 0, 2): return "tpidr_el0"
        case (3, 3, 13, 0, 3): return "tpidrro_el0"
        case (3, 3, 4, 2, 0): return "nzcv"
        case (3, 3, 4, 2, 1): return "daif"
        case (3, 3, 4, 4, 0): return "fpcr"
        case (3, 3, 4, 4, 1): return "fpsr"
        case (3, 3, 14, 0, 0): return "cntfrq_el0"
        case (3, 3, 14, 0, 1): return "cntpct_el0"
        case (3, 3, 14, 0, 2): return "cntvct_el0"
        case (3, 3, 0, 0, 1): return "ctr_el0"
        case (3, 3, 0, 0, 7): return "dczid_el0"
        default:
            return "s\(op0)_\(op1)_c\(crn)_c\(crm)_\(op2)"
        }
    }

    static func signExtend(_ value: UInt64, bits: Int) -> Int64 {
        let shift = 64 - bits
        return Int64(bitPattern: value << shift) >> shift
    }

    static func reg64(_ r: UInt32) -> String {
        r == 31 ? "xzr" : "x\(r)"
    }

    static func reg64OrSP(_ r: UInt32) -> String {
        r == 31 ? "sp" : "x\(r)"
    }

    static func reg32(_ r: UInt32) -> String {
        r == 31 ? "wzr" : "w\(r)"
    }

    static func reg32OrWSP(_ r: UInt32) -> String {
        r == 31 ? "wsp" : "w\(r)"
    }

    static func hexAddr(_ value: UInt64) -> String {
        String(format: "0x%llx", value)
    }

    static func formatSignedImm(_ value: Int64) -> String {
        if value < 0 {
            return String(format: "#-0x%llx", UInt64(-value))
        }
        return String(format: "#0x%llx", UInt64(value))
    }
}
