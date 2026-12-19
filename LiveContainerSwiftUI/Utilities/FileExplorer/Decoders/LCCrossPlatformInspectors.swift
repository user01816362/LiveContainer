//
//  LCCrossPlatformInspectors.swift
//  LiveContainerSwiftUI
//
//  Pure-Swift, read-only, bounds-checked forensic inspectors for cross-platform
//  app runtimes and databases: Unity IL2CPP, React Native / Hermes, Flutter AOT,
//  Capacitor/Cordova, Xamarin/.NET, CoreData, Realm, and MMKV.
//

import Foundation

/// Detects and inspects cross-platform runtimes, snapshots, and embedded databases.
enum LCCrossPlatformInspectors {
    private static let il2cppMagic: UInt32 = 0xFAB1_1BAF
    private static let hermesMagic: UInt64 = 0x1F19_03C1_03BC_1FC6
    private static let dartSnapshotMagic: UInt32 = 0xDCDC_F5F5

    /// Scans an app bundle (`bundleURL`) for cross-platform runtime frameworks,
    /// metadata artifacts, and embedded data stores.
    static func inspectBundleFrameworks(at bundleURL: URL) -> [LCResourceInspectionReport] {
        let fm = FileManager.default
        let frameworksURL = bundleURL.appendingPathComponent("Frameworks", isDirectory: true)
        var reports: [LCResourceInspectionReport] = []

        // 1. Flutter (Frameworks/App.framework + Frameworks/Flutter.framework)
        let appFW = frameworksURL.appendingPathComponent("App.framework", isDirectory: true)
        let flutterFW = frameworksURL.appendingPathComponent("Flutter.framework", isDirectory: true)
        if fm.fileExists(atPath: appFW.path) || fm.fileExists(atPath: flutterFW.path),
           let report = inspectFlutterBundle(appFrameworkURL: appFW, flutterFrameworkURL: flutterFW) {
            reports.append(report)
        }

        // 2. Unity IL2CPP (global-metadata.dat)
        for candidate in [
            bundleURL.appendingPathComponent("Data/Managed/Metadata/global-metadata.dat"),
            frameworksURL.appendingPathComponent("UnityFramework.framework/Data/Managed/Metadata/global-metadata.dat")
        ] where fm.fileExists(atPath: candidate.path) {
            if let report = inspectIL2CPP(at: candidate) { reports.append(report); break }
        }

        // 3. React Native / Hermes
        var foundRN = false
        for candidate in [bundleURL.appendingPathComponent("main.jsbundle"), bundleURL.appendingPathComponent("index.ios.bundle")]
        where fm.fileExists(atPath: candidate.path) {
            if let report = inspectHermes(at: candidate) { reports.append(report); foundRN = true; break }
            if let reader = try? LCBoundedFileReader(url: candidate) {
                reports.append(LCResourceInspectionReport(
                    format: "React Native JS Bundle",
                    summary: "Plain JavaScript bundle '\(candidate.lastPathComponent)' (\(reader.fileSize) B)",
                    metadata: ["File": candidate.lastPathComponent, "Size": "\(reader.fileSize) B", "Engine": "JavaScriptCore / Plain JS"],
                    items: []
                ))
                foundRN = true; break
            }
        }
        if !foundRN && fm.fileExists(atPath: frameworksURL.appendingPathComponent("hermes.framework").path) {
            reports.append(LCResourceInspectionReport(format: "React Native (Hermes)", summary: "hermes.framework detected in Frameworks/", metadata: ["Framework": "hermes.framework"], items: []))
        }

        // 4. Capacitor / Cordova & 5. Xamarin/.NET, CoreData, Realm, MMKV
        if let webReport = inspectCapacitorOrCordova(at: bundleURL, frameworksURL: frameworksURL) {
            reports.append(webReport)
        }
        scanAuxiliaryArtifacts(in: bundleURL, into: &reports)
        return reports
    }

    /// Inspects a single file for cross-platform runtime or database formats.
    static func inspectFile(at url: URL) -> LCResourceInspectionReport? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
        let ext = url.pathExtension.lowercased(), name = url.lastPathComponent
        if isDir.boolValue {
            if ext == "momd" { return inspectCoreDataModel(at: url) }
            if name == "App.framework" {
                let flutterFW = url.deletingLastPathComponent().appendingPathComponent("Flutter.framework", isDirectory: true)
                return inspectFlutterBundle(appFrameworkURL: url, flutterFrameworkURL: flutterFW)
            }
            return nil
        }
        guard let reader = try? LCBoundedFileReader(url: url), reader.fileSize >= 4,
              let head = try? reader.readUpTo(offset: 0, maxCount: 64) else { return nil }

        if head.lcReadUInt32(at: 0).map(UInt32.init(littleEndian:)) == il2cppMagic {
            return inspectIL2CPP(at: url)
        }
        if head.lcReadUInt64(at: 0).map(UInt64.init(littleEndian:)) == hermesMagic {
            return inspectHermes(at: url)
        }
        if (name == "App" || url.deletingLastPathComponent().lastPathComponent == "App.framework"),
           LCBoundedFileReader.isMachOFile(at: url),
           let flutter = inspectFlutterMachO(at: url, flutterFrameworkURL: nil) {
            return flutter
        }
        if ext == "realm" || (head.count >= 4 && head.starts(with: Data("T-DB".utf8))) {
            return LCResourceInspectionReport(
                format: "Realm Database",
                summary: "Realm database '\(name)' (\(reader.fileSize) B)",
                metadata: ["File": name, "Size": "\(reader.fileSize) B", "Header": head.starts(with: Data("T-DB".utf8)) ? "T-DB" : "Encrypted/Other"],
                items: []
            )
        }
        if ext == "mom" { return inspectCoreDataModel(at: url) }
        if name == "mmkv.default" || ext == "mmkv" {
            let payloadLen = head.lcReadUInt32(at: 0).map(UInt32.init(littleEndian:)) ?? 0
            return LCResourceInspectionReport(format: "MMKV Key-Value Store", summary: "MMKV store '\(name)' (\(reader.fileSize) B, payload \(payloadLen) B)", metadata: ["File": name, "File Size": "\(reader.fileSize) B", "Declared Payload": "\(payloadLen) B"], items: [])
        }
        if ext == "dll", head.count >= 2, head[head.startIndex] == 0x4D, head[head.startIndex + 1] == 0x5A {
            return LCResourceInspectionReport(format: ".NET / Xamarin Assembly", summary: "Managed PE assembly '\(name)' (\(reader.fileSize) B)", metadata: ["Assembly": name, "Size": "\(reader.fileSize) B", "Header": "MZ/PE"], items: [])
        }
        return nil
    }

    // MARK: - Unity IL2CPP (global-metadata.dat)

    private static func inspectIL2CPP(at url: URL) -> LCResourceInspectionReport? {
        guard let reader = try? LCBoundedFileReader(url: url), reader.fileSize >= 192,
              let hdr = try? reader.readData(offset: 0, count: 192),
              hdr.lcReadUInt32(at: 0).map(UInt32.init(littleEndian:)) == il2cppMagic,
              let version = hdr.lcReadInt32(at: 4).map(Int32.init(littleEndian:)),
              (16...60).contains(version) else { return nil }

        let i32: (Int) -> Int = { Int(hdr.lcReadInt32(at: $0).map(Int32.init(littleEndian:)) ?? 0) }
        let litOff = i32(8), litSize = i32(12), litDataOff = i32(16), litDataSize = i32(20)
        let identOff = i32(24), identSize = i32(28), typeDefSize = i32(164)
        let literalCount = max(0, litSize / 8)
        let preferredStrides = version >= 27 ? [88, 92, 96, 100, 104] : [92, 88, 100, 96, 104]
        let estimatedTypes = typeDefSize > 0
            ? (preferredStrides.first(where: { typeDefSize % $0 == 0 }).map { typeDefSize / $0 } ?? (typeDefSize / preferredStrides[0]))
            : 0

        var sampleLiterals: [String] = []
        if litOff > 0, litSize >= 8, litDataOff > 0, litDataSize > 0,
           UInt64(litOff) < reader.fileSize, UInt64(litDataOff) < reader.fileSize,
           let table = try? reader.readUpTo(offset: UInt64(litOff), maxCount: min(litSize, 64 * 8)) {
            for i in 0..<(table.count / 8) where sampleLiterals.count < 32 {
                let a = Int(table.lcReadInt32(at: i * 8).map(Int32.init(littleEndian:)) ?? -1)
                let b = Int(table.lcReadInt32(at: i * 8 + 4).map(Int32.init(littleEndian:)) ?? -1)
                let pair: (Int, Int)? = (a > 0 && a <= 256 && b >= 0 && b + a <= litDataSize) ? (a, b)
                    : (b > 0 && b <= 256 && a >= 0 && a + b <= litDataSize) ? (b, a) : nil
                guard let (len, idx) = pair,
                      let d = try? reader.readData(offset: UInt64(litDataOff) + UInt64(idx), count: len),
                      let s = String(data: d, encoding: .utf8), !s.isEmpty,
                      s.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { continue }
                sampleLiterals.append("literal \"\(s.prefix(80))\"")
            }
        }

        var assemblies: [String] = [], symbols: [String] = []
        if identOff > 0, identSize > 0, UInt64(identOff) < reader.fileSize,
           let identData = try? reader.readUpTo(offset: UInt64(identOff), maxCount: min(identSize, 512 * 1024)) {
            var start = 0
            while start < identData.count && (assemblies.count < 80 || symbols.count < 40) {
                let end = identData[identData.startIndex + start ..< identData.endIndex].firstIndex(of: 0).map { $0 - identData.startIndex } ?? identData.count
                let len = end - start
                if (3...128).contains(len) {
                    let tok = String(decoding: identData[identData.startIndex + start ..< identData.startIndex + end], as: UTF8.self)
                    if tok.hasSuffix(".dll") && assemblies.count < 80 { assemblies.append("assembly \(tok)") }
                    else if symbols.count < 40, tok.first?.isLetter == true,
                            tok.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == ".") }) {
                        symbols.append("symbol \(tok)")
                    }
                }
                start = end + 1
            }
        }

        let items = Array(assemblies.prefix(60)) + Array(sampleLiterals.prefix(32)) + Array(symbols.prefix(32))
        return LCResourceInspectionReport(
            format: "Unity IL2CPP Metadata",
            summary: "Unity IL2CPP v\(version): \(literalCount) string literals, ~\(estimatedTypes) types, \(assemblies.count) assemblies",
            metadata: [
                "Metadata Version": "v\(version)", "String Literals": "\(literalCount)",
                "Type Definitions (est.)": estimatedTypes > 0 ? "\(estimatedTypes)" : "unknown",
                "Identifier Table": "\(identSize) B", "Assemblies Found": "\(assemblies.count)", "File Size": "\(reader.fileSize) B"
            ],
            items: items
        )
    }

    // MARK: - React Native / Hermes (.hbc / main.jsbundle)

    private static func inspectHermes(at url: URL) -> LCResourceInspectionReport? {
        guard let reader = try? LCBoundedFileReader(url: url), reader.fileSize >= 64,
              let hdr = try? reader.readUpTo(offset: 0, maxCount: 128), hdr.count >= 64,
              hdr.lcReadUInt64(at: 0).map(UInt64.init(littleEndian:)) == hermesMagic else { return nil }

        let u32: (Int) -> UInt32 = { hdr.lcReadUInt32(at: $0).map(UInt32.init(littleEndian:)) ?? 0 }
        let version = u32(8), fileLength = u32(32), funcCount = u32(40), kindCount = u32(44)
        let identCount = u32(48), strCount = u32(52), overflowCount = u32(56), storageSize = u32(60)
        let sha1 = hdr[hdr.startIndex + 12 ..< hdr.startIndex + 32].map { String(format: "%02x", $0) }.joined()
        let strings = extractHermesStrings(
            reader: reader, funcCount: UInt64(funcCount), kindCount: UInt64(kindCount),
            identCount: UInt64(identCount), strCount: UInt64(strCount),
            overflowCount: UInt64(overflowCount), storageSize: UInt64(storageSize), maxStrings: 80
        )
        return LCResourceInspectionReport(
            format: "Hermes Bytecode (.hbc)",
            summary: "Hermes Bytecode v\(version): \(funcCount) functions, \(strCount) strings (\(reader.fileSize) B)",
            metadata: [
                "Hermes Bytecode Version": "v\(version)", "Source SHA-1": sha1, "Functions": "\(funcCount)",
                "Strings": "\(strCount)", "Identifiers": "\(identCount)", "String Storage": "\(storageSize) B", "Declared Length": "\(fileLength) B"
            ],
            items: strings
        )
    }

    private static func extractHermesStrings(
        reader: LCBoundedFileReader, funcCount: UInt64, kindCount: UInt64,
        identCount: UInt64, strCount: UInt64, overflowCount: UInt64, storageSize: UInt64, maxStrings: Int
    ) -> [String] {
        guard strCount > 0, storageSize > 0 else { return [] }
        let align4: (UInt64) -> UInt64 = { ($0 + 3) & ~3 }
        for headerSize: UInt64 in [128, 120] {
            var c = align4(headerSize)
            c = align4(c + funcCount * 16)
            c = align4(c + kindCount * 4)
            c = align4(c + identCount * 4)
            let smallOff = c
            let storageOff = align4(align4(smallOff + strCount * 4) + overflowCount * 8)
            guard storageOff < reader.fileSize, storageOff + storageSize <= reader.fileSize,
                  let small = try? reader.readUpTo(offset: smallOff, maxCount: Int(min(strCount, UInt64(maxStrings * 2))) * 4),
                  let storage = try? reader.readUpTo(offset: storageOff, maxCount: Int(min(storageSize, 256 * 1024))) else { continue }
            var results: [String] = []
            for i in 0..<(small.count / 4) where results.count < maxStrings {
                guard let e = small.lcReadUInt32(at: i * 4).map(UInt32.init(littleEndian:)) else { break }
                let isUTF16 = (e & 1) != 0, off = Int((e >> 1) & 0x007F_FFFF), len = Int((e >> 24) & 0xFF)
                let byteLen = isUTF16 ? len * 2 : len
                guard len > 0, len < 255, off + byteLen <= storage.count else { continue }
                let slice = storage[storage.startIndex + off ..< storage.startIndex + off + byteLen]
                let s = isUTF16 ? String(data: slice, encoding: .utf16LittleEndian) : String(data: slice, encoding: .utf8)
                if let s, s.count >= 2, s.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) {
                    results.append(String(s.prefix(100)))
                }
            }
            if !results.isEmpty { return results }
        }
        return []
    }

    // MARK: - Flutter (App.framework + Flutter.framework)

    private static func inspectFlutterBundle(appFrameworkURL: URL, flutterFrameworkURL: URL) -> LCResourceInspectionReport? {
        if let execURL = LCBoundedFileReader.resolveMachOExecutableURL(for: appFrameworkURL),
           let report = inspectFlutterMachO(at: execURL, flutterFrameworkURL: flutterFrameworkURL) {
            return report
        }
        let ver = readFlutterFrameworkVersion(at: flutterFrameworkURL)
        return LCResourceInspectionReport(
            format: "Flutter Framework Bundle",
            summary: "Flutter bundle detected\(ver.map { " (\($0))" } ?? "")",
            metadata: [
                "App.framework": FileManager.default.fileExists(atPath: appFrameworkURL.path) ? "present" : "missing",
                "Flutter.framework": FileManager.default.fileExists(atPath: flutterFrameworkURL.path) ? "present" : "missing",
                "Framework Version": ver ?? "unknown"
            ],
            items: []
        )
    }

    private static func inspectFlutterMachO(at url: URL, flutterFrameworkURL: URL?) -> LCResourceInspectionReport? {
        guard let reader = try? LCBoundedFileReader(url: url),
              let (sliceOff, sliceSize) = resolveMachO64Slice(reader: reader),
              let hdr = try? reader.readSliceData(sliceOffset: sliceOff, sliceSize: sliceSize, relativeOffset: 0, count: 32),
              hdr.lcReadUInt32(at: 0).map(UInt32.init(littleEndian:)) == 0xFEED_FACF,
              let ncmds = hdr.lcReadUInt32(at: 16).map(UInt32.init(littleEndian:)),
              let sizeofcmds = hdr.lcReadUInt32(at: 20).map(UInt32.init(littleEndian:)),
              sizeofcmds <= 1 * 1024 * 1024,
              let cmds = try? reader.readSliceData(sliceOffset: sliceOff, sliceSize: sliceSize, relativeOffset: 32, count: Int(sizeofcmds)) else { return nil }

        var segments: [(vmaddr: UInt64, vmsize: UInt64, fileoff: UInt64)] = []
        var preferredBase: UInt64?
        var symoff: UInt32 = 0, nsyms: UInt32 = 0, stroff: UInt32 = 0, strsize: UInt32 = 0
        var exportOff: UInt32 = 0, exportSize: UInt32 = 0
        var off = 0
        for _ in 0..<min(ncmds, 4096) {
            guard off + 8 <= cmds.count,
                  let cmd = cmds.lcReadUInt32(at: off).map(UInt32.init(littleEndian:)),
                  let cmdsize = cmds.lcReadUInt32(at: off + 4).map(UInt32.init(littleEndian:)),
                  cmdsize >= 8 else { break }
            let (nextOff, nextOv) = off.addingReportingOverflow(Int(cmdsize))
            guard !nextOv, nextOff <= cmds.count else { break }
            if cmd == 0x19 && cmdsize >= 56 { // LC_SEGMENT_64
                let segName = cmds.lcReadCString(at: off + 8, maxLength: 16)
                let vmaddr = cmds.lcReadUInt64(at: off + 24).map(UInt64.init(littleEndian:)) ?? 0
                let vmsize = cmds.lcReadUInt64(at: off + 32).map(UInt64.init(littleEndian:)) ?? 0
                let fileoff = cmds.lcReadUInt64(at: off + 40).map(UInt64.init(littleEndian:)) ?? 0
                segments.append((vmaddr, vmsize, fileoff))
                if segName == "__TEXT" {
                    preferredBase = vmaddr
                } else if preferredBase == nil && segName != "__PAGEZERO" {
                    preferredBase = vmaddr
                }
            } else if cmd == 0x2 && cmdsize >= 24 { // LC_SYMTAB
                symoff = cmds.lcReadUInt32(at: off + 8).map(UInt32.init(littleEndian:)) ?? 0
                nsyms = cmds.lcReadUInt32(at: off + 12).map(UInt32.init(littleEndian:)) ?? 0
                stroff = cmds.lcReadUInt32(at: off + 16).map(UInt32.init(littleEndian:)) ?? 0
                strsize = cmds.lcReadUInt32(at: off + 20).map(UInt32.init(littleEndian:)) ?? 0
            } else if cmd == 0x8000_0033 && cmdsize >= 16 { // LC_DYLD_EXPORTS_TRIE
                exportOff = cmds.lcReadUInt32(at: off + 8).map(UInt32.init(littleEndian:)) ?? 0
                exportSize = cmds.lcReadUInt32(at: off + 12).map(UInt32.init(littleEndian:)) ?? 0
            } else if (cmd == 0x22 || cmd == 0x8000_0022) && cmdsize >= 48 { // LC_DYLD_INFO / LC_DYLD_INFO_ONLY
                let candOff = cmds.lcReadUInt32(at: off + 40).map(UInt32.init(littleEndian:)) ?? 0
                let candSize = cmds.lcReadUInt32(at: off + 44).map(UInt32.init(littleEndian:)) ?? 0
                if exportSize == 0 && candSize > 0 {
                    exportOff = candOff
                    exportSize = candSize
                }
            }
            off = nextOff
        }

        let dartTargets: [String] = [
            "_kDartVmSnapshotData",
            "_kDartIsolateSnapshotData",
            "_kDartVmSnapshotInstructions",
            "_kDartIsolateSnapshotInstructions"
        ]
        let dartTargetSet = Set(dartTargets)
        var found: [String: UInt64] = [:]

        // 1. Scan LC_SYMTAB if present
        if nsyms > 0, strsize > 0, Int(nsyms) <= 100_000, Int(strsize) <= 8 * 1024 * 1024,
           let symData = try? reader.readSliceData(sliceOffset: sliceOff, sliceSize: sliceSize, relativeOffset: UInt64(symoff), count: min(Int(nsyms) * 16, 4 * 1024 * 1024)),
           let strData = try? reader.readSliceData(sliceOffset: sliceOff, sliceSize: sliceSize, relativeOffset: UInt64(stroff), count: min(Int(strsize), 4 * 1024 * 1024)) {
            for i in 0..<(symData.count / 16) {
                let strx = Int(symData.lcReadUInt32(at: i * 16).map(UInt32.init(littleEndian:)) ?? 0)
                guard strx > 0, strx < strData.count else { continue }
                let name = strData.lcReadCString(at: strx, maxLength: 64)
                if dartTargetSet.contains(name) { found[name] = symData.lcReadUInt64(at: i * 16 + 8).map(UInt64.init(littleEndian:)) ?? 0 }
            }
        }

        // 2. Also scan LC_DYLD_EXPORTS_TRIE / LC_DYLD_INFO_ONLY for stripped/modern Flutter App.framework binaries
        if found.count < dartTargets.count, exportSize > 0, UInt64(exportOff) < sliceSize,
           let trieData = try? reader.readSliceData(
               sliceOffset: sliceOff,
               sliceSize: sliceSize,
               relativeOffset: UInt64(exportOff),
               count: Int(min(UInt64(exportSize), min(sliceSize - UInt64(exportOff), 4 * 1024 * 1024)))
           ) {
            let base = preferredBase ?? 0
            for target in dartTargets where found[target] == nil {
                if let addr = lookupExportTrieSymbol(target, in: trieData, preferredBase: base) {
                    found[target] = addr
                }
            }
        }
        guard !found.isEmpty else { return nil }

        var metadata: [String: String] = ["Dart Symbols": found.keys.sorted().joined(separator: ", ")]
        var items: [String] = found.keys.sorted().map { "\($0) @ 0x\(String(found[$0] ?? 0, radix: 16))" }
        if let vmAddr = found["_kDartVmSnapshotData"],
           let seg = segments.first(where: { seg in
               let (segEnd, ov) = seg.vmaddr.addingReportingOverflow(seg.vmsize)
               return vmAddr >= seg.vmaddr && (ov || vmAddr < segEnd)
           }) {
            let fileOff = seg.fileoff &+ (vmAddr &- seg.vmaddr)
            if let snap = try? reader.readSliceData(sliceOffset: sliceOff, sliceSize: sliceSize, relativeOffset: fileOff, count: 512),
               snap.lcReadUInt32(at: 0).map(UInt32.init(littleEndian:)) == dartSnapshotMagic {
                let snapSize = snap.lcReadUInt64(at: 8).map(UInt64.init(littleEndian:)) ?? 0
                let snapKind = snap.lcReadUInt64(at: 16).map(UInt64.init(littleEndian:)) ?? 0
                let kindMap = [0: "Full", 1: "FullCore", 2: "FullJIT", 3: "FullAOT"]
                let hash = String(decoding: snap[snap.startIndex + 24 ..< snap.startIndex + 56], as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                let flags = snap.lcReadCString(at: 56, maxLength: 384)
                metadata["Snapshot Size"] = "\(snapSize) B"
                metadata["Snapshot Kind"] = kindMap[Int(snapKind)] ?? "Kind(\(snapKind))"
                if !hash.isEmpty { metadata["Snapshot Hash"] = hash }
                if !flags.isEmpty { metadata["Snapshot Flags"] = flags; items.append("flags: \(flags)") }
            }
            if let dartVer = scanDartSDKVersion(reader: reader, sliceOff: sliceOff, sliceSize: sliceSize, startOff: fileOff) {
                metadata["Dart SDK Version"] = dartVer
            }
        }
        if let flutterFW = flutterFrameworkURL, let ver = readFlutterFrameworkVersion(at: flutterFW) {
            metadata["Flutter Engine Version"] = ver
        }
        let hashShort = metadata["Snapshot Hash"].map { " (hash \($0.prefix(12))…)" } ?? ""
        return LCResourceInspectionReport(
            format: "Flutter AOT Snapshot (App.framework)",
            summary: "Flutter Dart AOT binary: \(found.count) snapshot symbols\(hashShort)",
            metadata: metadata,
            items: items
        )
    }

    private static func lookupExportTrieSymbol(
        _ symbol: String,
        in data: Data,
        preferredBase: UInt64
    ) -> UInt64? {
        guard !data.isEmpty else { return nil }
        let targetBytes = Array(symbol.utf8)
        var targetIdx = 0
        var nodeOffset = 0
        var visited = Set<Int>()

        for _ in 0..<64 {
            guard nodeOffset >= 0, nodeOffset < data.count, visited.insert(nodeOffset).inserted else {
                return nil
            }
            var cursor = nodeOffset
            guard let rawTermSize = readULEB128(data, cursor: &cursor, limit: data.count),
                  let termSize = Int(exactly: rawTermSize),
                  termSize <= data.count - cursor else {
                return nil
            }
            let childrenStart = cursor + termSize

            if targetIdx == targetBytes.count {
                guard termSize > 0 else { return nil }
                var termCursor = cursor
                let flags = readULEB128(data, cursor: &termCursor, limit: childrenStart) ?? 0
                if (flags & 0x08) != 0 { return nil } // re-export
                let rawVal = readULEB128(data, cursor: &termCursor, limit: childrenStart) ?? 0
                let kind = flags & 0x03
                return (kind == 2) ? rawVal : (preferredBase &+ rawVal)
            }

            cursor = childrenStart
            guard cursor < data.count else { return nil }
            let childCount = Int(data[data.startIndex + cursor])
            cursor += 1

            var matchedNext: (offset: Int, advance: Int)?
            for _ in 0..<childCount {
                guard cursor < data.count else { return nil }
                let labelStart = cursor
                while cursor < data.count && data[data.startIndex + cursor] != 0 {
                    cursor += 1
                }
                guard cursor < data.count else { return nil }
                let labelLen = cursor - labelStart
                cursor += 1 // skip NUL terminator
                guard let childOffRaw = readULEB128(data, cursor: &cursor, limit: data.count),
                      let childOff = Int(exactly: childOffRaw) else {
                    return nil
                }
                if matchedNext == nil, labelLen > 0, targetIdx + labelLen <= targetBytes.count {
                    var matches = true
                    for j in 0..<labelLen {
                        if data[data.startIndex + labelStart + j] != targetBytes[targetIdx + j] {
                            matches = false
                            break
                        }
                    }
                    if matches {
                        matchedNext = (childOff, labelLen)
                    }
                }
            }

            guard let next = matchedNext else { return nil }
            targetIdx += next.advance
            nodeOffset = next.offset
        }
        return nil
    }

    private static func readULEB128(_ data: Data, cursor: inout Int, limit: Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while cursor < limit {
            let byte = data[data.startIndex + cursor]
            cursor += 1
            if shift < 64 {
                result |= UInt64(byte & 0x7F) << shift
            }
            if (byte & 0x80) == 0 {
                return result
            }
            shift += 7
            if shift > 70 { return nil }
        }
        return nil
    }

    private static func scanDartSDKVersion(reader: LCBoundedFileReader, sliceOff: UInt64, sliceSize: UInt64, startOff: UInt64) -> String? {
        let len = Int(min(65_536, sliceSize > startOff ? sliceSize - startOff : 0))
        guard len >= 16, let buf = try? reader.readSliceData(sliceOffset: sliceOff, sliceSize: sliceSize, relativeOffset: startOff, count: len) else { return nil }
        for marker in [" (stable)", " (beta)", " (dev)"] {
            if let range = buf.range(of: Data(marker.utf8)) {
                let back = max(buf.startIndex, range.lowerBound - 16)
                let cand = String(decoding: buf[back..<range.upperBound], as: UTF8.self)
                if let digitStart = cand.firstIndex(where: \.isNumber) {
                    let ver = String(cand[digitStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if ver.contains(".") { return ver }
                }
            }
        }
        return nil
    }

    private static func resolveMachO64Slice(reader: LCBoundedFileReader) -> (UInt64, UInt64)? {
        guard reader.fileSize >= 32, let magic = try? reader.readUInt32(offset: 0, bigEndian: false) else { return nil }
        if magic == 0xFEED_FACF { return (0, reader.fileSize) }
        guard magic == 0xBEBA_FECA || magic == 0xCAFE_BABE,
              let nfat = try? reader.readUInt32(offset: 4, bigEndian: true), (1...16).contains(nfat) else { return nil }
        var fallback: (UInt64, UInt64)?
        for i in 0..<Int(nfat) {
            let base = UInt64(8 + i * 20)
            guard let cpu = try? reader.readUInt32(offset: base, bigEndian: true),
                  let off = try? reader.readUInt32(offset: base + 8, bigEndian: true),
                  let size = try? reader.readUInt32(offset: base + 12, bigEndian: true),
                  UInt64(off) + UInt64(size) <= reader.fileSize else { continue }
            if fallback == nil { fallback = (UInt64(off), UInt64(size)) }
            if cpu == 0x0100_000C { return (UInt64(off), UInt64(size)) }
        }
        return fallback
    }

    private static func readFlutterFrameworkVersion(at flutterFW: URL) -> String? {
        guard let data = try? Data(contentsOf: flutterFW.appendingPathComponent("Info.plist")),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        let parts = [dict["CFBundleShortVersionString"] as? String, dict["CFBundleVersion"] as? String].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " / ")
    }

    // MARK: - Capacitor / Cordova & Auxiliary Artifacts

    private static func inspectCapacitorOrCordova(at bundleURL: URL, frameworksURL: URL) -> LCResourceInspectionReport? {
        let fm = FileManager.default
        let capConfig = bundleURL.appendingPathComponent("capacitor.config.json")
        let publicIndex = bundleURL.appendingPathComponent("public/index.html")
        let wwwIndex = bundleURL.appendingPathComponent("www/index.html")
        let cordovaXML = bundleURL.appendingPathComponent("config.xml")
        let isCap = fm.fileExists(atPath: capConfig.path) || fm.fileExists(atPath: publicIndex.path) || fm.fileExists(atPath: frameworksURL.appendingPathComponent("Capacitor.framework").path)
        let isCordova = fm.fileExists(atPath: cordovaXML.path) || fm.fileExists(atPath: wwwIndex.path)
        guard isCap || isCordova else { return nil }

        var metadata: [String: String] = [:]
        if let data = try? Data(contentsOf: capConfig), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let v = json["appId"] as? String { metadata["App ID"] = v }
            if let v = json["appName"] as? String { metadata["App Name"] = v }
            if let v = json["webDir"] as? String { metadata["Web Dir"] = v }
            if let srv = json["server"] as? [String: Any], let u = srv["url"] as? String { metadata["Server URL"] = u }
        }
        let kind = isCap ? "Capacitor Web Runtime" : "Cordova Web Runtime"
        let items = [capConfig, publicIndex, wwwIndex, cordovaXML].filter { fm.fileExists(atPath: $0.path) }.map(\.lastPathComponent)
        return LCResourceInspectionReport(format: kind, summary: "\(kind) detected in app bundle", metadata: metadata, items: items)
    }

    private static func inspectCoreDataModel(at url: URL) -> LCResourceInspectionReport {
        let versions = ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "mom" }.map(\.lastPathComponent).sorted()
        return LCResourceInspectionReport(
            format: "CoreData Compiled Model",
            summary: "CoreData model '\(url.lastPathComponent)' (\(max(1, versions.count)) schema version\(versions.count == 1 ? "" : "s"))",
            metadata: ["Model": url.lastPathComponent, "Versions": "\(max(1, versions.count))"],
            items: versions
        )
    }

    private static func scanAuxiliaryArtifacts(in bundleURL: URL, into reports: inout [LCResourceInspectionReport]) {
        guard let top = try? FileManager.default.contentsOfDirectory(at: bundleURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return }
        let dlls = top.filter { $0.pathExtension.lowercased() == "dll" }.map(\.lastPathComponent).sorted()
        if !dlls.isEmpty {
            reports.append(LCResourceInspectionReport(format: "Xamarin / .NET Assemblies", summary: "\(dlls.count) .NET DLL assemblies found", metadata: ["DLL Count": "\(dlls.count)"], items: Array(dlls.prefix(100))))
        }
        let models = top.filter { ["momd", "mom"].contains($0.pathExtension.lowercased()) }.map(\.lastPathComponent).sorted()
        if !models.isEmpty {
            reports.append(LCResourceInspectionReport(format: "CoreData Models", summary: "\(models.count) CoreData model(s) detected", metadata: ["Model Count": "\(models.count)"], items: models))
        }
        let realms = top.filter { $0.pathExtension.lowercased() == "realm" }.map(\.lastPathComponent).sorted()
        if !realms.isEmpty {
            reports.append(LCResourceInspectionReport(format: "Realm Databases", summary: "\(realms.count) Realm database(s) detected", metadata: ["Realm Count": "\(realms.count)"], items: realms))
        }
        let mmkv = top.filter { $0.lastPathComponent == "mmkv.default" || $0.lastPathComponent.lowercased() == "mmkv" }.map(\.lastPathComponent)
        if !mmkv.isEmpty {
            reports.append(LCResourceInspectionReport(format: "MMKV Storage", summary: "MMKV key-value store detected", metadata: ["Entries": mmkv.joined(separator: ", ")], items: mmkv))
        }
    }
}
