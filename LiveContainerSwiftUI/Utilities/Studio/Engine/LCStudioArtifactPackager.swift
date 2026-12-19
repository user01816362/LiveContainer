//
//  LCStudioArtifactPackager.swift
//  LiveContainerSwiftUI
//
//  Clean-room `.framework` bundle assembler & ZIP exporter, pure-Swift `.deb`
//  (POSIX `ar` + ustar `tar.gz`) packager, and MIT/BSD `LCModuleHookShim.h` /
//  `substrate.h` declarations materialized into `.build/include/`.
//

import Compression
import Foundation
import MachO

enum LCStudioArtifactPackager: Sendable {

    // MARK: - Bundled Clean-Room Hook Headers (MIT/BSD)

    private static let moduleHookShimHeader = """
    /* LCModuleHookShim.h — Clean-room C/ObjC runtime hook declarations (MIT/BSD) */
    #ifndef LC_MODULE_HOOK_SHIM_H
    #define LC_MODULE_HOOK_SHIM_H
    #include <stddef.h>
    #include <stdint.h>
    #include <stdbool.h>
    #include <objc/runtime.h>
    #ifdef __cplusplus
    extern "C" {
    #endif
    typedef const void *MSImageRef;
    MSImageRef MSGetImageByName(const char *file) __attribute__((weak_import));
    void *MSFindSymbol(MSImageRef image, const char *name) __attribute__((weak_import));
    void MSHookFunction(void *symbol, void *replace, void **result) __attribute__((weak_import));
    void MSHookMessageEx(Class _class, SEL message, IMP hook, IMP *old) __attribute__((weak_import));
    #ifndef LC_MODULE_CONSTRUCTOR
    #define LC_MODULE_CONSTRUCTOR __attribute__((constructor))
    #endif
    #ifdef __cplusplus
    }
    #endif
    #endif
    """

    @discardableResult
    static func materializeModuleHookHeaders(in projectDir: URL, fileManager fm: FileManager = .default) throws -> URL {
        let includeDir = projectDir.appendingPathComponent(".build/include", isDirectory: true)
        let substrateDir = includeDir.appendingPathComponent("CydiaSubstrate", isDirectory: true)
        try fm.createDirectory(at: substrateDir, withIntermediateDirectories: true)
        let data = Data(moduleHookShimHeader.utf8)
        for target in [includeDir.appendingPathComponent("LCModuleHookShim.h"), includeDir.appendingPathComponent("substrate.h"), substrateDir.appendingPathComponent("CydiaSubstrate.h")] {
            if (try? Data(contentsOf: target)) != data { try data.write(to: target, options: .atomic) }
        }
        return includeDir
    }

    // MARK: - Dynamic `.framework` Assembler & ZIP Exporter

    static func assembleFrameworkBundle(
        dylibURL: URL,
        project: LCStudioProjectInfo,
        projectDir: URL,
        settings: LCStudioBuildSettings,
        destinationFrameworkURL: URL,
        fileManager fm: FileManager = .default
    ) throws {
        guard fm.fileExists(atPath: dylibURL.path) else {
            throw LCStudioBuildError.invalidExecutable("Compiled framework binary not found at \(dylibURL.lastPathComponent).")
        }
        try verifyMachODylib(at: dylibURL)

        let fwName = LCStudioBundlePackager.makeExecutableName(from: project.name)
        try fm.createDirectory(at: destinationFrameworkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationFrameworkURL.path) { try fm.removeItem(at: destinationFrameworkURL) }

        let headersDir = destinationFrameworkURL.appendingPathComponent("Headers", isDirectory: true)
        let modulesDir = destinationFrameworkURL.appendingPathComponent("Modules", isDirectory: true)
        try fm.createDirectory(at: headersDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: modulesDir, withIntermediateDirectories: true)

        let binDest = destinationFrameworkURL.appendingPathComponent(fwName)
        try fm.copyItem(at: dylibURL, to: binDest)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binDest.path)

        let copiedHeaders = try copyPublicHeaders(from: projectDir, into: headersDir, fileManager: fm)
        let umbrellaName = "\(fwName).h"
        let umbrellaURL = headersDir.appendingPathComponent(umbrellaName)
        if !fm.fileExists(atPath: umbrellaURL.path) {
            var lines = ["// Umbrella header for \(fwName).framework", "#import <Foundation/Foundation.h>", ""]
            for h in copiedHeaders.sorted() where h != umbrellaName { lines.append("#import <\(fwName)/\(h)>") }
            lines.append("")
            try Data(lines.joined(separator: "\n").utf8).write(to: umbrellaURL, options: .atomic)
        }

        let moduleMap = "framework module \(fwName) {\n  umbrella header \"\(umbrellaName)\"\n  export *\n  module * { export * }\n}\n"
        try Data(moduleMap.utf8).write(to: modulesDir.appendingPathComponent("module.modulemap"), options: .atomic)

        let marketingVer = settings.marketingVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let minOS = settings.minimumIOSVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let sdkVer = settings.sdkVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        var info: [String: Any] = [
            "CFBundleDevelopmentRegion": "en",
            "CFBundleExecutable": fwName,
            "CFBundleIdentifier": project.bundleIdentifier,
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": fwName,
            "CFBundlePackageType": "FMWK",
            "CFBundleShortVersionString": marketingVer.isEmpty ? "1.0" : marketingVer,
            "CFBundleVersion": String(max(1, settings.buildNumber)),
            "MinimumOSVersion": minOS.isEmpty ? project.minimumIOSVersion : minOS,
            "DTPlatformName": "iphoneos",
        ]
        if !sdkVer.isEmpty { info["DTSDKName"] = "iphoneos\(sdkVer)" }
        for (k, v) in settings.infoPlistEntries {
            let trimmed = k.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let safe = plistSafeObject(from: v) { info[trimmed] = safe }
        }
        let plistData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plistData.write(to: destinationFrameworkURL.appendingPathComponent("Info.plist"), options: .atomic)
    }

    static func exportFrameworkZip(frameworkURL: URL, project: LCStudioProjectInfo, settings: LCStudioBuildSettings, fileManager fm: FileManager = .default) throws -> URL {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: frameworkURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw LCStudioBuildError.noBuildArtifact("Compiled .framework bundle not found at \(frameworkURL.lastPathComponent).")
        }
        let safeName = LCStudioBundlePackager.sanitizeExportComponent(project.name, fallback: "StudioFramework")
        let safeVer = LCStudioBundlePackager.sanitizeExportComponent(settings.marketingVersion, fallback: "1.0")
        let exportURL = try lcExportArtifactFileURL(fileName: "\(safeName)-v\(safeVer).framework.zip", fileManager: fm)
        if fm.fileExists(atPath: exportURL.path) { try fm.removeItem(at: exportURL) }
        let fwFolder = frameworkURL.lastPathComponent.hasSuffix(".framework") ? frameworkURL.lastPathComponent : "\(safeName).framework"
        let mappings: [[String: Any]] = [["sourcePath": frameworkURL.path, "archivePrefix": fwFolder, "skipSymlinks": false, "excludedNames": [".DS_Store"]]]
        if let err = LCCreateZipArchive(exportURL.path, mappings) {
            try? fm.removeItem(at: exportURL)
            throw LCStudioBuildError.packagingFailed(err)
        }
        return exportURL
    }

    // MARK: - Pure-Swift Debian `.deb` Packager (POSIX ar + ustar tar.gz)

    static func exportDebPackage(dylibURL: URL, project: LCStudioProjectInfo, settings: LCStudioBuildSettings, rootless: Bool = true, filterBundleIdentifiers: [String] = [], fileManager fm: FileManager = .default) throws -> URL {
        guard fm.fileExists(atPath: dylibURL.path) else {
            throw LCStudioBuildError.noBuildArtifact("Compiled .dylib not found at \(dylibURL.lastPathComponent).")
        }
        try verifyMachODylib(at: dylibURL)
        let dylibData = try Data(contentsOf: dylibURL)
        let moduleName = LCStudioBundlePackager.makeExecutableName(from: project.name)
        let safeName = LCStudioBundlePackager.sanitizeExportComponent(project.name, fallback: moduleName)
        let safeVer = LCStudioBundlePackager.sanitizeExportComponent(settings.marketingVersion, fallback: "1.0")
        let arch = rootless ? "iphoneos-arm64" : "iphoneos-arm"
        let suffix = rootless ? "rootless" : "rootful"
        let pkgId = sanitizeDebianPackageID(project.bundleIdentifier)
        let installedKB = max(4, (dylibData.count + 1023) / 1024)
        let control = "Package: \(pkgId)\nName: \(project.name)\nVersion: \(safeVer)-\(max(1, settings.buildNumber))\nArchitecture: \(arch)\nDescription: \(project.name) built with LiveContainer Studio\nMaintainer: LiveContainer Studio\nAuthor: LiveContainer Studio\nSection: Tweaks\nInstalled-Size: \(installedKB)\n"
        let bundles = filterBundleIdentifiers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let filterPlist = try PropertyListSerialization.data(fromPropertyList: ["Filter": ["Bundles": bundles.isEmpty ? ["com.apple.UIKit"] : bundles]], format: .xml, options: 0)
        let now = UInt64(Date().timeIntervalSince1970)
        let controlTarGz = try gzipCompress(buildUstarTar(entries: [TarEntry(path: "./control", mode: 0o644, mtime: now, isDirectory: false, data: Data(control.utf8))]))
        let dirs = rootless
            ? ["./var/", "./var/jb/", "./var/jb/Library/", "./var/jb/Library/MobileSubstrate/", "./var/jb/Library/MobileSubstrate/DynamicLibraries/"]
            : ["./Library/", "./Library/MobileSubstrate/", "./Library/MobileSubstrate/DynamicLibraries/"]
        let base = dirs.last!
        var dataEntries = dirs.map { TarEntry(path: $0, mode: 0o755, mtime: now, isDirectory: true, data: Data()) }
        dataEntries.append(TarEntry(path: "\(base)\(moduleName).dylib", mode: 0o755, mtime: now, isDirectory: false, data: dylibData))
        dataEntries.append(TarEntry(path: "\(base)\(moduleName).plist", mode: 0o644, mtime: now, isDirectory: false, data: filterPlist))
        let dataTarGz = try gzipCompress(buildUstarTar(entries: dataEntries))
        let debData = buildPOSIXArArchive(members: [("debian-binary", Data("2.0\n".utf8), now), ("control.tar.gz", controlTarGz, now), ("data.tar.gz", dataTarGz, now)])
        let exportURL = try lcExportArtifactFileURL(fileName: "\(safeName)-v\(safeVer)-\(suffix).deb", fileManager: fm)
        try debData.write(to: exportURL, options: .atomic)
        return exportURL
    }

    static func plistSafeObject(from value: LCJSONValue) -> Any? {
        switch value {
        case .string(let s): return s
        case .int(let i): return i
        case .double(let d): return d.isFinite ? d : nil
        case .bool(let b): return b
        case .array(let arr): return arr.compactMap { plistSafeObject(from: $0) }
        case .object(let dict):
            var out: [String: Any] = [:]
            for (k, v) in dict { if let safe = plistSafeObject(from: v) { out[k] = safe } }
            return out
        case .null: return nil
        }
    }

    // MARK: - Private Packaging Helpers

    private struct TarEntry {
        let path: String
        let mode: UInt32
        let mtime: UInt64
        let isDirectory: Bool
        let data: Data
    }

    private static func copyPublicHeaders(from projectDir: URL, into headersDir: URL, fileManager fm: FileManager) throws -> [String] {
        var copied: [String] = []
        var seen = Set<String>()
        for dirName in ["Headers", "Include", "Sources"] {
            let root = projectDir.appendingPathComponent(dirName, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue,
                  let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) else { continue }
            for case let fileURL as URL in enumerator {
                let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard vals?.isRegularFile == true, vals?.isSymbolicLink != true, fileURL.pathExtension.lowercased() == "h" else { continue }
                let name = fileURL.lastPathComponent
                guard seen.insert(name).inserted else { continue }
                try fm.copyItem(at: fileURL, to: headersDir.appendingPathComponent(name))
                copied.append(name)
            }
        }
        return copied
    }

    private static func verifyMachODylib(at binaryURL: URL) throws {
        let reader = try LCBoundedFileReader(url: binaryURL)
        guard reader.fileSize >= 28 else { throw LCStudioBuildError.invalidExecutable("Binary is too small (\(reader.fileSize) bytes).") }
        let magicLE = try reader.readUInt32(offset: 0, bigEndian: false)
        let magicBE = try reader.readUInt32(offset: 0, bigEndian: true)
        if magicBE == FAT_MAGIC || magicBE == FAT_MAGIC_64 { return }
        let isBE: Bool
        switch magicLE {
        case MH_MAGIC_64, MH_MAGIC: isBE = false
        case MH_CIGAM_64, MH_CIGAM: isBE = true
        default: throw LCStudioBuildError.invalidExecutable("Unrecognized Mach-O magic in \(binaryURL.lastPathComponent).")
        }
        let fileType = try reader.readUInt32(offset: 12, bigEndian: isBE)
        guard fileType == UInt32(MH_DYLIB) else {
            throw LCStudioBuildError.invalidExecutable("Expected MH_DYLIB Mach-O binary, found filetype \(fileType).")
        }
    }

    private static func sanitizeDebianPackageID(_ raw: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789+-.")
        let clean = String(raw.lowercased().unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            .trimmingCharacters(in: CharacterSet(charactersIn: "-.+"))
        return clean.count >= 2 ? clean : "com.livecontainer.studio.module"
    }

    private static func buildPOSIXArArchive(members: [(name: String, data: Data, mtime: UInt64)]) -> Data {
        var out = Data("!<arch>\n".utf8)
        for m in members {
            let hdr = padASCII(m.name, 16) + padASCII("\(m.mtime)", 12) + padASCII("0", 6) + padASCII("0", 6) + padASCII("100644", 8) + padASCII("\(m.data.count)", 10) + "`\n"
            out.append(Data(hdr.utf8))
            out.append(m.data)
            if m.data.count % 2 != 0 { out.append(0x0A) }
        }
        return out
    }

    private static func padASCII(_ s: String, _ width: Int) -> String {
        let clipped = String(s.prefix(width))
        return clipped.count >= width ? clipped : clipped + String(repeating: " ", count: width - clipped.count)
    }

    private static func buildUstarTar(entries: [TarEntry]) -> Data {
        var tar = Data()
        for e in entries {
            var h = [UInt8](repeating: 0, count: 512)
            let (prefix, name) = splitTarPath(e.path)
            writeASCII(name, into: &h, at: 0, max: 100)
            writeASCII(String(format: "%07o\0", e.mode & 0o7777), into: &h, at: 100, max: 8)
            writeASCII("0000000\0", into: &h, at: 108, max: 8)
            writeASCII("0000000\0", into: &h, at: 116, max: 8)
            writeASCII(String(format: "%011lo\0", e.isDirectory ? 0 : e.data.count), into: &h, at: 124, max: 12)
            writeASCII(String(format: "%011llo\0", e.mtime), into: &h, at: 136, max: 12)
            for i in 148..<156 { h[i] = 0x20 }
            h[156] = e.isDirectory ? UInt8(ascii: "5") : UInt8(ascii: "0")
            writeASCII("ustar", into: &h, at: 257, max: 6)
            h[263] = UInt8(ascii: "0"); h[264] = UInt8(ascii: "0")
            writeASCII("root", into: &h, at: 265, max: 32)
            writeASCII("wheel", into: &h, at: 297, max: 32)
            if !prefix.isEmpty { writeASCII(prefix, into: &h, at: 345, max: 155) }
            let sum = h.reduce(0) { $0 + Int($1) }
            writeASCII(String(format: "%06o\0 ", sum), into: &h, at: 148, max: 8)
            tar.append(contentsOf: h)
            if !e.isDirectory && !e.data.isEmpty {
                tar.append(e.data)
                let rem = e.data.count % 512
                if rem != 0 { tar.append(Data(count: 512 - rem)) }
            }
        }
        tar.append(Data(count: 1024))
        return tar
    }

    private static func splitTarPath(_ path: String) -> (String, String) {
        if path.utf8.count <= 100 { return ("", path) }
        if let slash = path.lastIndex(of: "/") {
            let prefix = String(path[..<slash])
            let name = String(path[path.index(after: slash)...])
            if prefix.utf8.count <= 155 && name.utf8.count <= 100 { return (prefix, name) }
        }
        return ("", String(path.suffix(100)))
    }

    private static func writeASCII(_ text: String, into buf: inout [UInt8], at offset: Int, max: Int) {
        for (i, b) in text.utf8.prefix(max).enumerated() { buf[offset + i] = b }
    }

    private static func gzipCompress(_ input: Data) throws -> Data {
        var gzip = Data([0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])
        if input.isEmpty {
            gzip.append(contentsOf: [0x03, 0x00])
        } else {
            let cap = input.count + max(4096, input.count / 8)
            var dst = [UInt8](repeating: 0, count: cap)
            let size = input.withUnsafeBytes { raw -> Int in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(&dst, cap, ptr, input.count, nil, COMPRESSION_ZLIB)
            }
            guard size > 0 else { throw LCStudioBuildError.packagingFailed("Failed to gzip-compress Debian tarball.") }
            gzip.append(contentsOf: dst[0..<size])
        }
        var crc = crc32(input).littleEndian
        withUnsafeBytes(of: &crc) { gzip.append(contentsOf: $0) }
        var isize = UInt32(truncatingIfNeeded: input.count).littleEndian
        withUnsafeBytes(of: &isize) { gzip.append(contentsOf: $0) }
        return gzip
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : (crc >> 1) }
        }
        return ~crc
    }
}
