//
//  LCStudioBundlePackager.swift
//  LiveContainerSwiftUI
//
//  Pristine `MH_EXECUTE` `.app` bundle packager, Mach-O header verifier,
//  and standalone IPA exporter.
//

import Foundation
import MachO

// MARK: - Bundle Packager & Pristine MH_EXECUTE Verifier

enum LCStudioBundlePackager {
    /// Assembles a clean, unpatched `.app` bundle from a compiled `MH_EXECUTE` binary,
    /// writes a standard `Info.plist`, copies `Resources/`, and verifies the packaged
    /// executable remains a pristine `MH_EXECUTE` Mach-O binary.
    static func assembleAppBundle(
        executableURL: URL,
        project: LCStudioProjectInfo,
        projectDir: URL,
        settings: LCStudioBuildSettings,
        destinationAppURL: URL
    ) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: executableURL.path) else {
            throw LCStudioBuildError.invalidExecutable("Compiled executable does not exist at \(executableURL.lastPathComponent).")
        }

        // Verify source executable is a pristine MH_EXECUTE binary before packaging.
        try verifyPristineMachOExecutable(at: executableURL)

        let executableName = makeExecutableName(from: project.name)
        let parentDir = destinationAppURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        if fm.fileExists(atPath: destinationAppURL.path) {
            try fm.removeItem(at: destinationAppURL)
        }
        try fm.createDirectory(at: destinationAppURL, withIntermediateDirectories: true)

        // Copy executable and ensure POSIX 0755 permissions.
        let destExecURL = destinationAppURL.appendingPathComponent(executableName)
        try fm.copyItem(at: executableURL, to: destExecURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destExecURL.path)

        // Merge any custom Resources/Info.plist and copy other resources safely.
        var infoDict: [String: Any] = [:]
        let resourcesDir = projectDir.appendingPathComponent("Resources", isDirectory: true)
        var isResDir: ObjCBool = false
        if fm.fileExists(atPath: resourcesDir.path, isDirectory: &isResDir), isResDir.boolValue {
            let resourceItems = try fm.contentsOfDirectory(
                at: resourcesDir,
                includingPropertiesForKeys: [.isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )
            for item in resourceItems {
                let vals = try? item.resourceValues(forKeys: [.isSymbolicLinkKey])
                if vals?.isSymbolicLink == true { continue }

                let name = item.lastPathComponent
                if name == ".DS_Store" { continue }
                if name == "Info.plist" {
                    if let data = try? Data(contentsOf: item),
                       let parsed = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                        infoDict = parsed
                    }
                    continue
                }

                let destItemURL = destinationAppURL.appendingPathComponent(name)
                if fm.fileExists(atPath: destItemURL.path) {
                    try fm.removeItem(at: destItemURL)
                }
                try fm.copyItem(at: item, to: destItemURL)
            }
        }

        let marketingVersion = settings.marketingVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let minOS = settings.minimumIOSVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let sdkVer = settings.sdkVersion.trimmingCharacters(in: .whitespacesAndNewlines)

        if infoDict["CFBundleDevelopmentRegion"] == nil {
            infoDict["CFBundleDevelopmentRegion"] = "en"
        }
        infoDict["CFBundleDisplayName"] = project.name
        infoDict["CFBundleExecutable"] = executableName
        infoDict["CFBundleIdentifier"] = project.bundleIdentifier
        infoDict["CFBundleInfoDictionaryVersion"] = "6.0"
        infoDict["CFBundleName"] = executableName
        infoDict["CFBundlePackageType"] = "APPL"
        infoDict["CFBundleShortVersionString"] = marketingVersion.isEmpty ? "1.0" : marketingVersion
        infoDict["CFBundleVersion"] = String(max(1, settings.buildNumber))
        infoDict["LSRequiresIPhoneOS"] = true
        infoDict["MinimumOSVersion"] = minOS.isEmpty ? project.minimumIOSVersion : minOS
        infoDict["DTPlatformName"] = "iphoneos"
        if !sdkVer.isEmpty {
            infoDict["DTSDKName"] = "iphoneos\(sdkVer)"
        }
        if infoDict["UIDeviceFamily"] == nil {
            infoDict["UIDeviceFamily"] = [1, 2]
        }
        if infoDict["UILaunchScreen"] == nil && infoDict["UILaunchStoryboardName"] == nil {
            infoDict["UILaunchScreen"] = [String: Any]()
        }
        if infoDict["UISupportedInterfaceOrientations"] == nil {
            infoDict["UISupportedInterfaceOrientations"] = [
                "UIInterfaceOrientationPortrait",
                "UIInterfaceOrientationLandscapeLeft",
                "UIInterfaceOrientationLandscapeRight",
            ]
        }

        for (key, value) in settings.infoPlistEntries {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty, let safeValue = LCStudioArtifactPackager.plistSafeObject(from: value) {
                infoDict[trimmedKey] = safeValue
            }
        }

        for (key, value) in settings.usageDescriptions {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty && !trimmedValue.isEmpty {
                infoDict[trimmedKey] = trimmedValue
            }
        }

        let plistData = try PropertyListSerialization.data(
            fromPropertyList: infoDict,
            format: .xml,
            options: 0
        )
        try plistData.write(to: destinationAppURL.appendingPathComponent("Info.plist"), options: .atomic)

        // Final integrity check on the packaged executable.
        try verifyPristineMachOExecutable(at: destExecURL)
    }

    /// Reads the Mach-O header(s) via bounded POSIX `pread(2)` (`LCBoundedFileReader`)
    /// and verifies every slice has `filetype == MH_EXECUTE`, rejecting LiveContainer-patched
    /// `MH_DYLIB` binaries and non-Mach-O files.
    static func verifyPristineMachOExecutable(at executableURL: URL) throws {
        let reader: LCBoundedFileReader
        do {
            reader = try LCBoundedFileReader(url: executableURL)
        } catch {
            throw LCStudioBuildError.invalidExecutable(error.localizedDescription)
        }

        guard reader.fileSize >= 28 else {
            throw LCStudioBuildError.invalidExecutable("File is too small (\(reader.fileSize) bytes) to be a valid Mach-O binary.")
        }

        let magicLE = try reader.readUInt32(offset: 0, bigEndian: false)
        let magicBE = try reader.readUInt32(offset: 0, bigEndian: true)

        if magicBE == FAT_MAGIC || magicBE == FAT_MAGIC_64 {
            let nfat = try reader.readUInt32(offset: 4, bigEndian: true)
            guard nfat >= 1 && nfat <= 32 else {
                throw LCStudioBuildError.invalidExecutable("Invalid universal Mach-O architecture count (\(nfat)).")
            }

            let isFat64 = (magicBE == FAT_MAGIC_64)
            let entrySize: UInt64 = isFat64 ? 32 : 20

            for index in 0..<UInt64(nfat) {
                let entryOffset = 8 + index * entrySize
                let sliceOffset: UInt64
                if isFat64 {
                    sliceOffset = try reader.readUInt64(offset: entryOffset + 8, bigEndian: true)
                } else {
                    sliceOffset = UInt64(try reader.readUInt32(offset: entryOffset + 8, bigEndian: true))
                }
                try verifyThinMachOSlice(reader: reader, sliceOffset: sliceOffset, sliceDescription: "slice \(index)")
            }
            return
        }

        if magicLE == MH_MAGIC_64 || magicLE == MH_MAGIC || magicLE == MH_CIGAM_64 || magicLE == MH_CIGAM {
            try verifyThinMachOSlice(reader: reader, sliceOffset: 0, sliceDescription: "main binary")
            return
        }

        throw LCStudioBuildError.invalidExecutable("Unrecognized Mach-O magic header (0x\(String(format: "%08X", magicLE))).")
    }

    private static func verifyThinMachOSlice(
        reader: LCBoundedFileReader,
        sliceOffset: UInt64,
        sliceDescription: String
    ) throws {
        let sliceMagicLE = try reader.readUInt32(offset: sliceOffset, bigEndian: false)
        let isBigEndianSlice: Bool
        switch sliceMagicLE {
        case MH_MAGIC_64, MH_MAGIC:
            isBigEndianSlice = false
        case MH_CIGAM_64, MH_CIGAM:
            isBigEndianSlice = true
        default:
            throw LCStudioBuildError.invalidExecutable("Invalid Mach-O magic in \(sliceDescription).")
        }

        let fileType = try reader.readUInt32(offset: sliceOffset + 12, bigEndian: isBigEndianSlice)
        if fileType == UInt32(MH_DYLIB) {
            throw LCStudioBuildError.patchedDylibExecutableRejected
        }
        guard fileType == UInt32(MH_EXECUTE) else {
            throw LCStudioBuildError.invalidExecutable(
                "Mach-O \(sliceDescription) has filetype \(fileType), expected MH_EXECUTE (\(MH_EXECUTE))."
            )
        }
    }

    static func makeExecutableName(from projectName: String) -> String {
        let parts = projectName
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let joined = parts.map { part -> String in
            guard let first = part.first else { return "" }
            return String(first).uppercased() + part.dropFirst()
        }.joined()
        if joined.isEmpty {
            return "StudioApp"
        }
        if let first = joined.first, first.isNumber {
            return "App\(joined)"
        }
        return String(joined.prefix(64))
    }

    static func sanitizeExportComponent(_ raw: String, fallback: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.controlCharacters)
        let cleaned = raw
            .components(separatedBy: invalid)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "-")
        return cleaned.isEmpty ? fallback : String(cleaned.prefix(80))
    }
}

// MARK: - Standalone IPA Exporter

enum LCStudioIPAExporter {
    /// Verifies the `.app` bundle's main executable is a pristine `MH_EXECUTE` binary
    /// (rejecting LiveContainer-patched `MH_DYLIB` executables) and zips `Payload/<App>.app`
    /// into `tmp/LCExports/<SafeName>-v<ver>.ipa` via `LCCreateZipArchive`.
    static func exportStandaloneIPA(
        appBundleURL: URL,
        project: LCStudioProjectInfo,
        settings: LCStudioBuildSettings
    ) throws -> URL {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: appBundleURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw LCStudioBuildError.noBuildArtifact("Compiled .app bundle not found at \(appBundleURL.lastPathComponent).")
        }
        let bundleVals = try? appBundleURL.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard bundleVals?.isSymbolicLink != true else {
            throw LCStudioBuildError.packagingFailed("App bundle cannot be a symbolic link.")
        }

        guard let executableURL = LCBoundedFileReader.resolveMachOExecutableURL(for: appBundleURL) else {
            throw LCStudioBuildError.invalidExecutable("Unable to locate main Mach-O executable inside \(appBundleURL.lastPathComponent).")
        }

        // Strict guarantee: reject LiveContainer-patched MH_DYLIB executables!
        try LCStudioBundlePackager.verifyPristineMachOExecutable(at: executableURL)

        let safeName = LCStudioBundlePackager.sanitizeExportComponent(project.name, fallback: "StudioApp")
        let safeVersion = LCStudioBundlePackager.sanitizeExportComponent(settings.marketingVersion, fallback: "1.0")
        let exportURL = try lcExportArtifactFileURL(fileName: "\(safeName)-v\(safeVersion).ipa", fileManager: fm)

        if fm.fileExists(atPath: exportURL.path) {
            try fm.removeItem(at: exportURL)
        }

        let appFolderName = appBundleURL.lastPathComponent.hasSuffix(".app")
            ? appBundleURL.lastPathComponent
            : "\(safeName).app"

        let mappings: [[String: Any]] = [[
            "sourcePath": appBundleURL.path,
            "archivePrefix": "Payload/\(appFolderName)",
            "skipSymlinks": false,
            "excludedNames": [
                "LCAppInfo.plist",
                "LCAppIconLight.png",
                "LCAppIconDark.png",
                "LiveContainer.tmp",
                "LCUserData",
                ".DS_Store",
            ],
        ]]

        if let archiveError = LCCreateZipArchive(exportURL.path, mappings) {
            try? fm.removeItem(at: exportURL)
            throw LCStudioBuildError.packagingFailed(archiveError)
        }

        guard fm.fileExists(atPath: exportURL.path) else {
            throw LCStudioBuildError.packagingFailed("IPA archive was not written to \(exportURL.lastPathComponent).")
        }

        return exportURL
    }
}
