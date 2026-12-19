//
//  LCCrashReportAnalyzer.swift
//  LiveContainerSwiftUI
//
//  Apple `.ips` (two-part JSON) and legacy `.crash` text report parser,
//  Mach-O UUID matcher against installed LiveContainer apps & saved dumps,
//  unslid vmaddr/file-offset translator, symbolicator, and annotated ARM64
//  disassembly provider around the crashing PC.
//

import Foundation

struct LCCrashBinaryImage: Identifiable, Hashable, Sendable {
    let id: Int, name: String
    let path: String?, uuid: String?, arch: String?
    let baseAddress: UInt64, size: UInt64
    var source: String? = nil
    var matchedLocalURL: URL? = nil, matchedDumpId: String? = nil
}

struct LCCrashFrame: Identifiable, Hashable, Sendable {
    var id: Int { frameIndex }
    let frameIndex: Int
    var imageIndex: Int?, imageName: String, imageOffset: UInt64?
    let runtimeAddress: UInt64?
    var unslidVMAddress: UInt64?, fileOffset: UInt64?
    let rawSymbol: String?
    var symbolicatedName: String?, symbolOffset: UInt64?
}

struct LCCrashAnalysisReport: Sendable {
    let format: String
    let processName: String?, bundleIdentifier: String?, appVersion: String?, osVersion: String?, timestamp: String?
    let exceptionType: String?, exceptionSignal: String?, exceptionSubtype: String?
    let terminationNamespace: String?, terminationIndicator: String?, terminationReason: String?
    let faultingThreadIndex: Int?
    let crashingRegisters: [(name: String, valueHex: String)]
    let crashingPCUnslidVM: UInt64?, crashingPCFileOffset: UInt64?, crashingLRUnslidVM: UInt64?, crashingLRFileOffset: UInt64?
    let matchedImages: [LCCrashBinaryImage], faultingThreadFrames: [LCCrashFrame]
    let disassemblyTargetImage: String?, disassemblyLines: [String], diagnostics: [String]

    func renderMarkdownReport() -> String {
        var lines = ["# Crash Report Analysis (\(format))", ""]
        for (k, v) in [("Process", processName), ("Bundle ID", bundleIdentifier), ("App Version", appVersion), ("OS Version", osVersion), ("Timestamp", timestamp)] {
            if let v { lines.append("- **\(k)**: `\(v)`") }
        }
        lines.append("\n## Exception & Termination")
        if let et = exceptionType { lines.append("- **Exception**: `\(et)`\(exceptionSignal.map { " (\($0))" } ?? "")") }
        if let sub = exceptionSubtype { lines.append("- **Subtype**: `\(sub)`") }
        if let ns = terminationNamespace { lines.append("- **Termination**: `\(ns)`\(terminationIndicator.map { " — \($0)" } ?? "")") }
        if let reason = terminationReason { lines.append("- **Reason**: \(reason)") }
        if let ft = faultingThreadIndex { lines.append("- **Faulting Thread**: #\(ft)") }
        if !crashingRegisters.isEmpty {
            lines.append("\n## Faulting Registers\n`" + crashingRegisters.map { "\($0.name)=\($0.valueHex)" }.joined(separator: "  ") + "`")
            if let pc = crashingPCUnslidVM { lines.append(String(format: "- **Crashing PC (unslid)**: `0x%llX`%@", pc, crashingPCFileOffset.map { String(format: ", file_offset=0x%llX", $0) } ?? "")) }
            if let lr = crashingLRUnslidVM { lines.append(String(format: "- **Crashing LR (unslid)**: `0x%llX`%@", lr, crashingLRFileOffset.map { String(format: ", file_offset=0x%llX", $0) } ?? "")) }
        }
        if !matchedImages.isEmpty {
            lines.append("\n## Matched Local Binaries / Dumps (\(matchedImages.count))")
            for img in matchedImages {
                let loc = img.matchedLocalURL?.path ?? img.matchedDumpId.map { "Dump: \($0)" } ?? "unmatched"
                lines.append("- **\(img.name)** UUID=`\(img.uuid ?? "?")` base=`\(String(format: "0x%llX", img.baseAddress))` -> `\(loc)`")
            }
        }
        if !faultingThreadFrames.isEmpty {
            lines.append("\n## Faulting Thread Backtrace (\(faultingThreadFrames.count) frames)")
            for f in faultingThreadFrames.prefix(40) {
                let sym = f.symbolicatedName ?? f.rawSymbol ?? "???"
                let symOff = f.symbolOffset.map { String(format: " + 0x%llX", $0) } ?? ""
                let vm = f.unslidVMAddress.map { String(format: "vm=0x%llX", $0) } ?? f.imageOffset.map { String(format: "off=+0x%llX", $0) } ?? ""
                let fo = f.fileOffset.map { String(format: " file=0x%llX", $0) } ?? ""
                lines.append("`#\(f.frameIndex)` **\(f.imageName)** `\(sym)\(symOff)` (\(vm)\(fo))")
            }
        }
        if !disassemblyLines.isEmpty {
            lines.append("\n## Annotated ARM64 Disassembly Around Crashing PC\(disassemblyTargetImage.map { " (\($0))" } ?? "")\n```asm")
            lines.append(contentsOf: disassemblyLines); lines.append("```")
        }
        if !diagnostics.isEmpty { lines.append("\n## Diagnostics"); diagnostics.forEach { lines.append("- \($0)") } }
        return lines.joined(separator: "\n")
    }
}

/// Parses Apple `.ips` and legacy `.crash` reports and enriches them with local Mach-O symbolication
/// and annotated ARM64 disassembly around the crashing PC.
enum LCCrashReportAnalyzer {
    private static let maxReportBytes = 8 * 1024 * 1024

    private struct ParsedDraft {
        var format: String
        var processName: String?, bundleIdentifier: String?, appVersion: String?, osVersion: String?, timestamp: String?
        var exceptionType: String?, exceptionSignal: String?, exceptionSubtype: String?
        var terminationNamespace: String?, terminationIndicator: String?, terminationReason: String?
        var faultingThreadIndex: Int?, pcRuntime: UInt64?, lrRuntime: UInt64?
        var registers: [(name: String, valueHex: String)] = []
        var images: [LCCrashBinaryImage] = [], frames: [LCCrashFrame] = [], diagnostics: [String] = []
    }

    private struct BinarySymbolContext {
        let context: LCMachOParsedSliceContext, functionStarts: [LCMachOFunctionStart]
        let symbolMap: [UInt64: String], sortedSymbolAddrs: [UInt64]
    }

    static func analyze(fileURL: URL, searchBundleURLs: [URL] = [], dumpsRootURL: URL? = nil, bundleIDHint: String? = nil) throws -> LCCrashAnalysisReport {
        let reader = try LCBoundedFileReader(url: fileURL)
        let data = try reader.readData(offset: 0, count: Int(min(reader.fileSize, UInt64(maxReportBytes))))
        return analyze(rawText: String(decoding: data, as: UTF8.self), searchBundleURLs: searchBundleURLs, dumpsRootURL: dumpsRootURL, bundleIDHint: bundleIDHint)
    }

    static func analyze(rawText: String, searchBundleURLs: [URL] = [], dumpsRootURL: URL? = nil, bundleIDHint: String? = nil) -> LCCrashAnalysisReport {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        var draft = trimmed.hasPrefix("{") ? parseIPSJSON(trimmed) : parseLegacyCrash(trimmed)
        if draft.bundleIdentifier == nil, let hint = bundleIDHint, !hint.isEmpty { draft.bundleIdentifier = hint }

        // 1. Match usedImages UUIDs against installed apps & saved dumps
        let neededUUIDs = Set(draft.images.compactMap(\.uuid))
        let localMatches = matchLocalBinaries(neededUUIDs: neededUUIDs, bundleURLs: searchBundleURLs, preferredBundleID: draft.bundleIdentifier ?? bundleIDHint)
        let dumpMatches = matchSavedDumps(neededUUIDs: neededUUIDs, dumpsRootURL: dumpsRootURL)
        for idx in draft.images.indices {
            guard let uuid = draft.images[idx].uuid else { continue }
            draft.images[idx].matchedLocalURL = localMatches[uuid]
            draft.images[idx].matchedDumpId = dumpMatches[uuid]
        }
        let matchedImages = draft.images.filter { $0.matchedLocalURL != nil || $0.matchedDumpId != nil }

        // 2. Lazily build Mach-O symbol contexts for matched binaries
        var symbolCache: [Int: BinarySymbolContext] = [:]
        func loadContext(forImageIndex imgIdx: Int) -> BinarySymbolContext? {
            if let cached = symbolCache[imgIdx] { return cached }
            guard imgIdx >= 0, imgIdx < draft.images.count, let url = draft.images[imgIdx].matchedLocalURL,
                  let ctx = try? LCMachOParser.parseSliceContext(at: url) else { return nil }
            let starts = (try? LCMachOFunctionStartsParser.extractFunctionStarts(context: ctx)) ?? []
            var symMap: [UInt64: String] = [:]
            if let symRes = try? LCMachOSymbolsParser.parseSymbols(context: ctx) {
                for s in symRes.symbols where s.address != 0 && symMap[s.address] == nil {
                    symMap[s.address] = s.demangledName.isEmpty ? s.rawName : s.demangledName
                }
            }
            if !ctx.overview.header.isEncrypted && ctx.overview.selectedSlice.is64Bit,
               let objc = try? LCMachOObjCDumper.dumpMetadata(context: ctx, maxClasses: 15_000, maxProtocols: 0, maxCategories: 4_000) {
                for cls in objc.classes {
                    for m in cls.classMethods where m.implementationAddress != 0 { symMap[m.implementationAddress] = "+[\(cls.name) \(m.name)]" }
                    for m in cls.instanceMethods where m.implementationAddress != 0 { symMap[m.implementationAddress] = "-[\(cls.name) \(m.name)]" }
                }
                for cat in objc.categories {
                    for m in cat.classMethods where m.implementationAddress != 0 { symMap[m.implementationAddress] = "+[\(cat.className)(\(cat.name)) \(m.name)]" }
                    for m in cat.instanceMethods where m.implementationAddress != 0 { symMap[m.implementationAddress] = "-[\(cat.className)(\(cat.name)) \(m.name)]" }
                }
            }
            let built = BinarySymbolContext(context: ctx, functionStarts: starts, symbolMap: symMap, sortedSymbolAddrs: symMap.keys.sorted())
            symbolCache[imgIdx] = built
            return built
        }

        // 3. Unslid vmaddr, fileOffset & symbolication per frame
        for i in draft.frames.indices {
            guard let imgIdx = draft.frames[i].imageIndex ?? findImageIndex(for: draft.frames[i].runtimeAddress, in: draft.images),
                  imgIdx < draft.images.count else { continue }
            let img = draft.images[imgIdx]
            let cleanRT = draft.frames[i].runtimeAddress.map { $0 & 0x0000_7FFF_FFFF_FFFF }
            guard let off = draft.frames[i].imageOffset ?? cleanRT.flatMap({ $0 >= img.baseAddress ? $0 - img.baseAddress : nil }) else { continue }
            if let bctx = loadContext(forImageIndex: imgIdx) {
                let unslid = bctx.context.vmMap.preferredLoadAddress &+ off
                draft.frames[i].unslidVMAddress = unslid
                draft.frames[i].fileOffset = bctx.context.vmMap.fileOffset(forVMAddress: unslid)
                let (sym, delta) = symbolicate(address: unslid, using: bctx)
                if let sym {
                    draft.frames[i].symbolicatedName = sym
                    draft.frames[i].symbolOffset = delta
                }
            } else {
                draft.frames[i].unslidVMAddress = (isMainExecutable(img, in: draft.images) ? 0x1_0000_0000 : 0) &+ off
            }
        }

        // 4. Crashing PC / LR unslid vmaddr + file offset
        var pcUnslid: UInt64?; var pcFileOffset: UInt64?; var pcImageIdx: Int?
        var lrUnslid: UInt64?; var lrFileOffset: UInt64?
        if let rawPC = draft.pcRuntime {
            let pcRT = rawPC & 0x0000_7FFF_FFFF_FFFF
            if let idx = findImageIndex(for: pcRT, in: draft.images) {
                pcImageIdx = idx
                let off = pcRT - draft.images[idx].baseAddress
                if let bctx = loadContext(forImageIndex: idx) {
                    pcUnslid = bctx.context.vmMap.preferredLoadAddress &+ off
                    pcFileOffset = pcUnslid.flatMap { bctx.context.vmMap.fileOffset(forVMAddress: $0) }
                } else {
                    pcUnslid = (isMainExecutable(draft.images[idx], in: draft.images) ? 0x1_0000_0000 : 0) &+ off
                }
            }
        }
        if pcUnslid == nil, let top = draft.frames.first {
            pcUnslid = top.unslidVMAddress; pcFileOffset = top.fileOffset; pcImageIdx = top.imageIndex
        }
        if let rawLR = draft.lrRuntime {
            let lrRT = rawLR & 0x0000_7FFF_FFFF_FFFF
            if let idx = findImageIndex(for: lrRT, in: draft.images) {
                let off = lrRT - draft.images[idx].baseAddress
                if let bctx = loadContext(forImageIndex: idx) {
                    let unslid = bctx.context.vmMap.preferredLoadAddress &+ off
                    lrUnslid = unslid; lrFileOffset = bctx.context.vmMap.fileOffset(forVMAddress: unslid)
                } else {
                    lrUnslid = (isMainExecutable(draft.images[idx], in: draft.images) ? 0x1_0000_0000 : 0) &+ off
                }
            }
        }

        // 5. Annotated ARM64 disassembly around crashing PC via LCARM64Disassembler
        var disasmLines: [String] = []; var disasmImageName: String?
        if let idx = pcImageIdx, let targetPC = pcUnslid,
           let localURL = draft.images[idx].matchedLocalURL, let bctx = loadContext(forImageIndex: idx) {
            disasmImageName = draft.images[idx].name
            do {
                let disasm = try LCARM64Disassembler.disassembleFunction(
                    context: bctx.context, rootURL: localURL, needsSecurityScope: false,
                    targetAddress: targetPC, functionStarts: bctx.functionStarts,
                    symbolMap: bctx.symbolMap, stringMap: [:], maxInstructions: 64
                )
                let alignedPC = targetPC & ~UInt64(0x3)
                if let fnName = disasm.functionName {
                    disasmLines.append("; \(fnName) (\(String(format: "0x%llX - 0x%llX", disasm.startAddress, disasm.endAddress)))")
                }
                for insn in disasm.instructions { disasmLines.append("\(insn.address == alignedPC ? ">>> " : "    ")\(insn.formattedLine)") }
            } catch {
                draft.diagnostics.append("Disassembly around PC failed: \(error.localizedDescription)")
            }
        }

        return LCCrashAnalysisReport(
            format: draft.format, processName: draft.processName, bundleIdentifier: draft.bundleIdentifier,
            appVersion: draft.appVersion, osVersion: draft.osVersion, timestamp: draft.timestamp,
            exceptionType: draft.exceptionType, exceptionSignal: draft.exceptionSignal, exceptionSubtype: draft.exceptionSubtype,
            terminationNamespace: draft.terminationNamespace, terminationIndicator: draft.terminationIndicator, terminationReason: draft.terminationReason,
            faultingThreadIndex: draft.faultingThreadIndex, crashingRegisters: draft.registers,
            crashingPCUnslidVM: pcUnslid, crashingPCFileOffset: pcFileOffset, crashingLRUnslidVM: lrUnslid, crashingLRFileOffset: lrFileOffset,
            matchedImages: matchedImages, faultingThreadFrames: draft.frames,
            disassemblyTargetImage: disasmImageName, disassemblyLines: disasmLines, diagnostics: draft.diagnostics
        )
    }

    // MARK: - Apple .ips Two-Part JSON & Legacy .crash Parsers

    private static func parseIPSJSON(_ text: String) -> ParsedDraft {
        var draft = ParsedDraft(format: "ips_json")
        var headerDict: [String: Any]?; var bodyDict: [String: Any]?
        if let nl = text.firstIndex(of: "\n") {
            let l1 = String(text[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = String(text[text.index(after: nl)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let d1 = l1.data(using: .utf8), let o1 = try? JSONSerialization.jsonObject(with: d1) as? [String: Any],
               let d2 = rest.data(using: .utf8), let o2 = try? JSONSerialization.jsonObject(with: d2) as? [String: Any] {
                headerDict = o1; bodyDict = o2
            }
        }
        if bodyDict == nil, let d = text.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { bodyDict = o }
        if let h = headerDict {
            draft.processName = h["app_name"] as? String; draft.bundleIdentifier = h["bundleID"] as? String
            draft.appVersion = h["app_version"] as? String; draft.osVersion = h["os_version"] as? String; draft.timestamp = h["timestamp"] as? String
        }
        guard let body = bodyDict else { draft.diagnostics.append("Failed to decode .ips JSON body."); return draft }
        draft.processName = draft.processName ?? (body["procName"] as? String)
        draft.timestamp = draft.timestamp ?? (body["captureTime"] as? String)
        if draft.osVersion == nil, let osv = body["osVersion"] as? [String: Any] {
            draft.osVersion = [osv["train"] as? String ?? "", osv["build"] as? String ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
        }
        if let exc = body["exception"] as? [String: Any] {
            draft.exceptionType = exc["type"] as? String; draft.exceptionSignal = exc["signal"] as? String
            draft.exceptionSubtype = exc["subtype"] as? String ?? (exc["codes"] as? String)
        }
        if let term = body["termination"] as? [String: Any] {
            draft.terminationNamespace = term["namespace"] as? String; draft.terminationIndicator = term["indicator"] as? String
            if let reasons = term["reasons"] as? [String], !reasons.isEmpty { draft.terminationReason = reasons.joined(separator: "; ") }
            else if let byProc = term["byProc"] as? String { draft.terminationReason = "Terminated by \(byProc)" }
        }
        for (idx, img) in (body["usedImages"] as? [[String: Any]] ?? []).enumerated() {
            let name = (img["name"] as? String) ?? (img["path"] as? String).map { ($0 as NSString).lastPathComponent } ?? "image_\(idx)"
            draft.images.append(LCCrashBinaryImage(
                id: idx, name: name, path: img["path"] as? String, uuid: (img["uuid"] as? String).flatMap(normalizeUUID),
                arch: img["arch"] as? String, baseAddress: parseUInt64(img["base"]) ?? 0, size: parseUInt64(img["size"]) ?? 0,
                source: img["source"] as? String
            ))
        }
        let threads = body["threads"] as? [[String: Any]] ?? []
        let faultIdx = (body["faultingThread"] as? Int) ?? threads.firstIndex(where: { ($0["triggered"] as? Bool) == true })
        draft.faultingThreadIndex = faultIdx
        guard let fi = faultIdx, fi >= 0, fi < threads.count else { return draft }
        let thread = threads[fi]
        if let state = thread["threadState"] as? [String: Any] {
            for key in ["pc", "lr", "sp", "fp", "cpsr", "esr", "far"] {
                guard let val = (state[key] as? [String: Any]).flatMap({ parseUInt64($0["value"]) }) ?? parseUInt64(state[key]) else { continue }
                draft.registers.append((key, String(format: "0x%llx", val)))
                if key == "pc" { draft.pcRuntime = val } else if key == "lr" { draft.lrRuntime = val }
            }
            for (i, reg) in (state["x"] as? [[String: Any]] ?? []).prefix(12).enumerated() {
                if let val = parseUInt64(reg["value"]) { draft.registers.append(("x\(i)", String(format: "0x%llx", val))) }
            }
        }
        for (fIdx, rf) in (thread["frames"] as? [[String: Any]] ?? []).enumerated() {
            let imgIdx = rf["imageIndex"] as? Int
            let img = imgIdx.flatMap { $0 >= 0 && $0 < draft.images.count ? draft.images[$0] : nil }
            let imgOff = parseUInt64(rf["imageOffset"])
            draft.frames.append(LCCrashFrame(frameIndex: fIdx, imageIndex: imgIdx, imageName: img?.name ?? "unknown", imageOffset: imgOff,
                runtimeAddress: img.flatMap { b in imgOff.map { b.baseAddress &+ $0 } }, unslidVMAddress: nil, fileOffset: nil,
                rawSymbol: rf["symbol"] as? String, symbolicatedName: nil, symbolOffset: parseUInt64(rf["symbolLocation"])))
        }
        return draft
    }

    private static func parseLegacyCrash(_ text: String) -> ParsedDraft {
        var draft = ParsedDraft(format: "legacy_crash")
        enum Section { case header, crashedThread, threadState, binaryImages, other }
        var section: Section = .header; var imageIndexByName: [String: Int] = [:]

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Binary Images:") { section = .binaryImages; continue }
            if line.localizedCaseInsensitiveContains("crashed with arm thread state") { section = .threadState; continue }
            if line.hasPrefix("Thread ") && line.contains("Crashed:") {
                section = .crashedThread
                let parts = line.split(separator: " ")
                if parts.count >= 2, let idx = Int(parts[1]) { draft.faultingThreadIndex = idx }
                continue
            }
            if line.isEmpty { if section == .crashedThread || section == .threadState { section = .other }; continue }

            switch section {
            case .header:
                if let v = valueAfterPrefix(line, "Process:") { draft.processName = v.components(separatedBy: " ").first }
                else if let v = valueAfterPrefix(line, "Identifier:") { draft.bundleIdentifier = v }
                else if let v = valueAfterPrefix(line, "Version:") { draft.appVersion = v }
                else if let v = valueAfterPrefix(line, "OS Version:") { draft.osVersion = v }
                else if let v = valueAfterPrefix(line, "Date/Time:") { draft.timestamp = v }
                else if let v = valueAfterPrefix(line, "Exception Type:") { draft.exceptionType = v }
                else if let v = valueAfterPrefix(line, "Exception Subtype:") { draft.exceptionSubtype = v }
                else if let v = valueAfterPrefix(line, "Exception Codes:"), draft.exceptionSubtype == nil { draft.exceptionSubtype = v }
                else if let v = valueAfterPrefix(line, "Termination Reason:") { draft.terminationReason = v }
                else if let v = valueAfterPrefix(line, "Triggered by Thread:"), let idx = Int(v) { draft.faultingThreadIndex = idx }
            case .crashedThread:
                let tok = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                guard tok.count >= 3, let fIdx = Int(tok[0]), let addr = parseHex(tok[2]) else { continue }
                var imgOff: UInt64?
                if tok.count >= 6, tok[4] == "+", let base = parseHex(tok[3]), let delta = UInt64(tok[5]) { imgOff = addr >= base ? (addr - base) : delta }
                draft.frames.append(LCCrashFrame(frameIndex: fIdx, imageIndex: nil, imageName: tok[1], imageOffset: imgOff, runtimeAddress: addr,
                    unslidVMAddress: nil, fileOffset: nil, rawSymbol: tok.count > 3 ? tok.dropFirst(3).joined(separator: " ") : nil, symbolicatedName: nil, symbolOffset: nil))
            case .threadState:
                let tok = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                var i = 0
                while i + 1 < tok.count {
                    if tok[i].hasSuffix(":"), let val = parseHex(tok[i + 1]) {
                        let name = String(tok[i].dropLast()).lowercased()
                        draft.registers.append((name, String(format: "0x%llx", val)))
                        if name == "pc" { draft.pcRuntime = val } else if name == "lr" { draft.lrRuntime = val }
                        i += 2
                    } else { i += 1 }
                }
            case .binaryImages:
                guard let dash = line.range(of: " - "), let base = parseHex(String(line[..<dash.lowerBound]).trimmingCharacters(in: .whitespaces)) else { continue }
                let tok = String(line[dash.upperBound...]).split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                guard tok.count >= 4, let end = parseHex(tok[0]) else { continue }
                imageIndexByName[tok[1]] = draft.images.count
                draft.images.append(LCCrashBinaryImage(id: draft.images.count, name: tok[1], path: tok.last(where: { $0.hasPrefix("/") }),
                    uuid: tok.first(where: { $0.hasPrefix("<") && $0.hasSuffix(">") }).flatMap(normalizeUUID),
                    arch: tok[2], baseAddress: base, size: end > base ? (end - base) : 0))
            case .other: break
            }
        }
        for i in draft.frames.indices {
            if let idx = findImageIndex(for: draft.frames[i].runtimeAddress, in: draft.images) ?? imageIndexByName[draft.frames[i].imageName] {
                draft.frames[i].imageIndex = idx; draft.frames[i].imageName = draft.images[idx].name
                if draft.frames[i].imageOffset == nil, let rt = draft.frames[i].runtimeAddress, rt >= draft.images[idx].baseAddress {
                    draft.frames[i].imageOffset = rt - draft.images[idx].baseAddress
                }
            }
        }
        return draft
    }

    // MARK: - UUID Matching & Symbolication Helpers

    private static func matchLocalBinaries(neededUUIDs: Set<String>, bundleURLs: [URL], preferredBundleID: String?) -> [String: URL] {
        guard !neededUUIDs.isEmpty else { return [:] }
        var matched: [String: URL] = [:]
        let ordered = bundleURLs.sorted { lhs, rhs in
            let l = preferredBundleID.map { lhs.lastPathComponent.localizedCaseInsensitiveContains($0) } ?? false
            let r = preferredBundleID.map { rhs.lastPathComponent.localizedCaseInsensitiveContains($0) } ?? false
            return l && !r
        }
        for bundleURL in ordered where matched.count < neededUUIDs.count {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: bundleURL.path, isDirectory: &isDir) else { continue }
            let bins = isDir.boolValue ? LCMachOParser.listBundleTargets(bundleURL: bundleURL).map(\.executableURL) : [bundleURL]
            for binURL in bins where matched.count < neededUUIDs.count {
                for norm in readMachOUUIDsFast(at: binURL) {
                    if neededUUIDs.contains(norm), matched[norm] == nil {
                        matched[norm] = binURL
                    }
                }
            }
        }
        return matched
    }

    /// Fast ~2 KB Mach-O header + `LC_UUID`-only reader avoiding full segment/CMS/CodeDirectory parsing.
    private static func readMachOUUIDsFast(at url: URL) -> [String] {
        guard let reader = try? LCBoundedFileReader(url: url), reader.fileSize >= 32,
              let head = try? reader.readUpTo(offset: 0, maxCount: 512), head.count >= 28,
              let magic = head.lcReadUInt32(at: 0).map(UInt32.init(littleEndian:)) else {
            return []
        }

        var slices: [(offset: UInt64, size: UInt64)] = []
        if magic == 0xFEED_FACF || magic == 0xFEED_FACE {
            slices.append((0, reader.fileSize))
        } else if magic == 0xBEBA_FECA || magic == 0xBFBA_FECA {
            // Fat / Universal Mach-O (big-endian fat_header: magic + nfat_arch)
            let isFat64 = (magic == 0xBFBA_FECA)
            let entrySize = isFat64 ? 32 : 20
            let nfat = min(Int(head.lcReadUInt32(at: 4).map(UInt32.init(bigEndian:)) ?? 0), 16)
            for i in 0..<nfat {
                let pos = 8 + i * entrySize
                guard pos + entrySize <= head.count else { break }
                let off: UInt64
                let size: UInt64
                if isFat64 {
                    off = head.lcReadUInt64(at: pos + 8).map(UInt64.init(bigEndian:)) ?? 0
                    size = head.lcReadUInt64(at: pos + 16).map(UInt64.init(bigEndian:)) ?? 0
                } else {
                    off = UInt64(head.lcReadUInt32(at: pos + 8).map(UInt32.init(bigEndian:)) ?? 0)
                    size = UInt64(head.lcReadUInt32(at: pos + 12).map(UInt32.init(bigEndian:)) ?? 0)
                }
                let (end, ov) = off.addingReportingOverflow(size)
                if !ov, size >= 32, end <= reader.fileSize {
                    slices.append((off, size))
                }
            }
        } else {
            return []
        }

        var uuids: [String] = []
        for slice in slices {
            guard let mh = try? reader.readSliceData(sliceOffset: slice.offset, sliceSize: slice.size, relativeOffset: 0, count: 32),
                  let sliceMagic = mh.lcReadUInt32(at: 0).map(UInt32.init(littleEndian:)),
                  sliceMagic == 0xFEED_FACF || sliceMagic == 0xFEED_FACE,
                  let ncmds = mh.lcReadUInt32(at: 16).map(UInt32.init(littleEndian:)),
                  let sizeofcmds = mh.lcReadUInt32(at: 20).map(UInt32.init(littleEndian:)) else {
                continue
            }
            let headerSize: UInt64 = (sliceMagic == 0xFEED_FACF) ? 32 : 28
            let readLen = Int(min(UInt64(sizeofcmds), min(65_536, slice.size > headerSize ? slice.size - headerSize : 0)))
            guard readLen >= 24,
                  let cmds = try? reader.readSliceData(sliceOffset: slice.offset, sliceSize: slice.size, relativeOffset: headerSize, count: readLen) else {
                continue
            }
            var cursor = 0
            for _ in 0..<min(ncmds, 4096) {
                guard cursor + 8 <= cmds.count,
                      let cmd = cmds.lcReadUInt32(at: cursor).map(UInt32.init(littleEndian:)),
                      let cmdsize = cmds.lcReadUInt32(at: cursor + 4).map(UInt32.init(littleEndian:)),
                      cmdsize >= 8 else { break }
                let (nextCursor, ov) = cursor.addingReportingOverflow(Int(cmdsize))
                guard !ov, nextCursor <= cmds.count else { break }
                if cmd == 0x1B && cmdsize >= 24 { // LC_UUID
                    let bytes = cmds[(cmds.startIndex + cursor + 8)..<(cmds.startIndex + cursor + 24)]
                    let hex = bytes.map { String(format: "%02X", $0) }.joined()
                    if let formatted = normalizeUUID(hex) {
                        uuids.append(formatted)
                    }
                    break
                }
                cursor = nextCursor
            }
        }
        return uuids
    }

    private static func isMainExecutable(_ img: LCCrashBinaryImage, in images: [LCCrashBinaryImage]) -> Bool {
        if let src = img.source {
            return src == "P"
        }
        if images.contains(where: { $0.source == "P" }) {
            return false
        }
        return img.id == 0
    }

    private static func matchSavedDumps(neededUUIDs: Set<String>, dumpsRootURL: URL?) -> [String: String] {
        guard !neededUUIDs.isEmpty, let root = dumpsRootURL,
              let dirs = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [:] }
        let decoder = LCDumpJSON.makeDecoder()
        var matched: [String: String] = [:]
        for dir in dirs {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
                  let manifest = try? decoder.decode(LCDumpManifest.self, from: data) else { continue }
            for t in manifest.targets {
                guard let norm = t.uuid.flatMap(normalizeUUID), neededUUIDs.contains(norm), matched[norm] == nil else { continue }
                matched[norm] = "\(manifest.dumpId)/\(t.slug)"
            }
        }
        return matched
    }

    private static func symbolicate(address: UInt64, using bctx: BinarySymbolContext) -> (String?, UInt64?) {
        if let exact = bctx.symbolMap[address] { return (exact, 0) }
        if !bctx.functionStarts.isEmpty {
            var lo = 0, hi = bctx.functionStarts.count - 1; var cand: LCMachOFunctionStart?
            while lo <= hi {
                let mid = (lo + hi) / 2
                if bctx.functionStarts[mid].startAddress <= address { cand = bctx.functionStarts[mid]; lo = mid + 1 } else { hi = mid - 1 }
            }
            if let fn = cand, fn.endAddress.map({ address < $0 }) ?? (address - fn.startAddress < 0x100_000) {
                return (bctx.symbolMap[fn.startAddress] ?? String(format: "sub_0x%llX", fn.startAddress), address - fn.startAddress)
            }
        }
        let addrs = bctx.sortedSymbolAddrs
        var lo = 0, hi = addrs.count - 1; var best: UInt64?
        while lo <= hi {
            let mid = (lo + hi) / 2
            if addrs[mid] <= address { best = addrs[mid]; lo = mid + 1 } else { hi = mid - 1 }
        }
        if let best, address - best < 0x10_000, let name = bctx.symbolMap[best] { return (name, address - best) }
        return (nil, nil)
    }

    private static func findImageIndex(for runtimeAddress: UInt64?, in images: [LCCrashBinaryImage]) -> Int? {
        guard let rawAddr = runtimeAddress, rawAddr != 0 else { return nil }
        let addr = rawAddr & 0x0000_7FFF_FFFF_FFFF
        guard addr != 0 else { return nil }

        // 1. Prefer exact bounds match against images with known non-zero size.
        if let exactIdx = images.firstIndex(where: { img in
            guard img.baseAddress > 0, img.size > 0 else { return false }
            let (end, ov) = img.baseAddress.addingReportingOverflow(img.size)
            return addr >= img.baseAddress && (ov || addr < end)
        }) {
            return exactIdx
        }

        // 2. Fallback for images with size == 0: conservative 16 KiB window, closest base <= addr.
        var bestIdx: Int?
        var bestDelta: UInt64 = .max
        for (idx, img) in images.enumerated() where img.baseAddress > 0 && img.size == 0 && addr >= img.baseAddress {
            let delta = addr - img.baseAddress
            if delta < 0x4000 && delta < bestDelta {
                bestDelta = delta
                bestIdx = idx
            }
        }
        return bestIdx
    }

    static func normalizeUUID(_ raw: String) -> String? {
        let hex = Array(raw.uppercased().filter { ($0 >= "0" && $0 <= "9") || ($0 >= "A" && $0 <= "F") })
        guard hex.count == 32 else { return nil }
        return "\(String(hex[0..<8]))-\(String(hex[8..<12]))-\(String(hex[12..<16]))-\(String(hex[16..<20]))-\(String(hex[20..<32]))"
    }

    private static func parseUInt64(_ raw: Any?) -> UInt64? {
        if let u = raw as? UInt64 { return u }
        if let i = raw as? Int, i >= 0 { return UInt64(i) }
        if let n = raw as? NSNumber { return n.uint64Value }
        return (raw as? String).flatMap { parseHex($0) ?? UInt64($0) }
    }
    private static func parseHex(_ raw: String) -> UInt64? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return (s.hasPrefix("0x") || s.hasPrefix("0X")) ? UInt64(s.dropFirst(2), radix: 16) : nil
    }
    private static func valueAfterPrefix(_ line: String, _ prefix: String) -> String? {
        guard line.hasPrefix(prefix) else { return nil }
        let val = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        return val.isEmpty ? nil : val
    }
}
