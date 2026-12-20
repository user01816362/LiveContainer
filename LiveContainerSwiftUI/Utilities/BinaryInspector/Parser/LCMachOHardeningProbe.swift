//
//  LCMachOHardeningProbe.swift
//  LiveContainerSwiftUI
//
//  Binary hardening symbol probe, dylib dependency evaluation, and
//  LiveContainer Compatibility Doctor.
//

import Foundation
import MachO

extension LCMachOParser {
    // MARK: - Hardening Probe & Compatibility Doctor

    static func probeHardeningSymbols(
        reader: LCBoundedFileReader,
        sliceOffset: UInt64,
        sliceSize: UInt64,
        strtabOffset: UInt64?,
        strtabSize: UInt32,
        importedSymbols: [String]
    ) -> (usesARC: Bool, hasStackCanary: Bool) {
        var usesARC = importedSymbols.contains { $0 == "_objc_release" || $0 == "_objc_retain" || $0 == "_objc_storeStrong" }
        var hasCanary = importedSymbols.contains { $0 == "___stack_chk_fail" || $0 == "___stack_chk_guard" }
        if usesARC && hasCanary {
            return (true, true)
        }
        guard let strtabOffset, strtabSize > 0, strtabOffset < sliceSize else {
            return (usesARC, hasCanary)
        }
        let availableInSlice = sliceSize - strtabOffset
        let readLen = Int(min(UInt64(strtabSize), min(availableInSlice, 4 * 1024 * 1024)))
        guard let data = try? reader.readSliceData(
            sliceOffset: sliceOffset,
            sliceSize: sliceSize,
            relativeOffset: strtabOffset,
            count: readLen
        ) else {
            return (usesARC, hasCanary)
        }
        if !usesARC {
            usesARC = data.range(of: Data("_objc_release".utf8)) != nil
        }
        if !hasCanary {
            hasCanary = data.range(of: Data("___stack_chk_fail".utf8)) != nil
        }
        return (usesARC, hasCanary)
    }

    static func evaluateDylibDependencies(
        dylibs: [LCMachODylibDependency],
        rpaths: [String],
        binaryURL: URL,
        bundleRootURL: URL?
    ) -> [LCMachODylibDependency] {
        let fm = FileManager.default
        let binaryDir = binaryURL.deletingLastPathComponent()

        return dylibs.map { dep in
            guard dep.kind != .id else { return dep }
            let path = dep.path

            // Detect jailbreak-only paths or module substrate dependencies
            if path.hasPrefix("/var/jb/") || path.hasPrefix("/Library/MobileSubstrate/")
                || path.contains("CydiaSubstrate") || path.contains("libellekit") || path.contains("libhooker") {
                return LCMachODylibDependency(
                    index: dep.index,
                    path: path,
                    kind: dep.kind,
                    currentVersion: dep.currentVersion,
                    compatibilityVersion: dep.compatibilityVersion,
                    statusNote: "Jailbreak substrate path — LiveContainer redirects CydiaSubstrate/ElleKit via ModuleLoader if supported; otherwise may fail to load.",
                    isPotentiallyBroken: true
                )
            }

            // Skip Apple system frameworks, usr libraries, and iOS dyld-shared-cache Swift stdlib shims
            if path.hasPrefix("/System/") || path.hasPrefix("/usr/lib/") || path.hasPrefix("@rpath/libswift") {
                return dep
            }

            // Check embedded bundle references when bundleRootURL is available
            if let bundleRootURL {
                let resolvedCandidates: [URL]
                if path.hasPrefix("@executable_path/") {
                    let tail = String(path.dropFirst("@executable_path/".count))
                    resolvedCandidates = [bundleRootURL.appendingPathComponent(tail)]
                } else if path.hasPrefix("@loader_path/") {
                    let tail = String(path.dropFirst("@loader_path/".count))
                    resolvedCandidates = [binaryDir.appendingPathComponent(tail)]
                } else if path.hasPrefix("@rpath/") {
                    let tail = String(path.dropFirst("@rpath/".count))
                    var candidates: [URL] = [
                        bundleRootURL.appendingPathComponent("Frameworks").appendingPathComponent(tail),
                        binaryDir.appendingPathComponent("Frameworks").appendingPathComponent(tail),
                        binaryDir.appendingPathComponent(tail),
                    ]
                    for rp in rpaths {
                        if rp == "@executable_path" {
                            candidates.append(bundleRootURL.appendingPathComponent(tail))
                        } else if rp.hasPrefix("@executable_path/") {
                            let rpTail = String(rp.dropFirst("@executable_path/".count))
                            candidates.append(bundleRootURL.appendingPathComponent(rpTail).appendingPathComponent(tail))
                        } else if rp == "@loader_path" {
                            candidates.append(binaryDir.appendingPathComponent(tail))
                        } else if rp.hasPrefix("@loader_path/") {
                            let rpTail = String(rp.dropFirst("@loader_path/".count))
                            candidates.append(binaryDir.appendingPathComponent(rpTail).appendingPathComponent(tail))
                        }
                    }
                    resolvedCandidates = candidates
                } else {
                    resolvedCandidates = []
                }

                if !resolvedCandidates.isEmpty {
                    let exists = resolvedCandidates.contains { fm.fileExists(atPath: $0.standardizedFileURL.path) }
                    if !exists {
                        let isWeak = dep.kind == .weak
                        return LCMachODylibDependency(
                            index: dep.index,
                            path: path,
                            kind: dep.kind,
                            currentVersion: dep.currentVersion,
                            compatibilityVersion: dep.compatibilityVersion,
                            statusNote: isWeak ? "Weak dependency not present in bundle." : "Missing from app bundle — may crash dyld at launch.",
                            isPotentiallyBroken: !isWeak
                        )
                    }
                }
            }

            return dep
        }
    }

    static func runCompatibilityDoctor(
        header: LCMachOHeaderInfo,
        dylibs: [LCMachODylibDependency],
        codeSign: LCMachOCodeSignInfo
    ) -> [LCMachOCompatibilityFinding] {
        var findings: [LCMachOCompatibilityFinding] = []

        // 1. FairPlay encryption
        if header.isEncrypted {
            findings.append(LCMachOCompatibilityFinding(
                id: "encryption",
                severity: .error,
                title: "FairPlay Encrypted (cryptid = \(header.cryptID))",
                detail: "Encrypted App Store binaries cannot be loaded by LiveContainer or have their metadata decoded."
            ))
        } else {
            findings.append(LCMachOCompatibilityFinding(
                id: "encryption",
                severity: .ok,
                title: "Unencrypted Binary",
                detail: "Mach-O pages are decrypted (cryptid = 0) and ready for guest loading and inspection."
            ))
        }

        // 2. Architecture
        if header.architectureName == "arm64" {
            findings.append(LCMachOCompatibilityFinding(
                id: "arch",
                severity: .ok,
                title: "Native arm64 Architecture",
                detail: "Standard iOS arm64 ABI — fully compatible with LiveContainer's dyld guest loader."
            ))
        } else if header.architectureName == "arm64e" {
            findings.append(LCMachOCompatibilityFinding(
                id: "arch",
                severity: .warning,
                title: "arm64e Pointer-Auth ABI",
                detail: "arm64e binaries require PAC-compatible signing/ABI alignment and may fail on non-arm64e setups."
            ))
        } else if !header.is64Bit {
            findings.append(LCMachOCompatibilityFinding(
                id: "arch",
                severity: .warning,
                title: "32-Bit Architecture (\(header.architectureName))",
                detail: "Requires a configured 32-bit emulator app in LiveContainer App Settings."
            ))
        } else {
            findings.append(LCMachOCompatibilityFinding(
                id: "arch",
                severity: .warning,
                title: "Non-iOS Architecture (\(header.architectureName))",
                detail: "This slice targets \(header.architectureName) rather than arm64."
            ))
        }

        // 3. Mach-O file type & LiveContainer patch status
        if header.fileType == UInt32(MH_EXECUTE) {
            findings.append(LCMachOCompatibilityFinding(
                id: "filetype",
                severity: .warning,
                title: "Unpatched MH_EXECUTE Binary",
                detail: "LiveContainer patches guest executables to MH_DYLIB at launch/install time so dlopen() can load them."
            ))
        } else if header.fileType == UInt32(MH_DYLIB) {
            findings.append(LCMachOCompatibilityFinding(
                id: "filetype",
                severity: .ok,
                title: "MH_DYLIB Loadable Image",
                detail: "Binary is structured as a dynamic library (or LiveContainer-patched guest executable)."
            ))
        }

        // 4. ModuleLoader status
        let hasModuleLoader = dylibs.contains {
            $0.path.localizedCaseInsensitiveContains("ModuleLoader")
                || $0.path.localizedCaseInsensitiveContains("TweakLoader")
        }
        if hasModuleLoader {
            findings.append(LCMachOCompatibilityFinding(
                id: "moduleloader",
                severity: .ok,
                title: "ModuleLoader Linked",
                detail: "ModuleLoader.dylib is linked into this binary for module injection, spoof profiles, and live debugging."
            ))
        } else if header.hasDisabledModuleLoaderMarker {
            findings.append(LCMachOCompatibilityFinding(
                id: "moduleloader",
                severity: .warning,
                title: "ModuleLoader Injection Disabled",
                detail: "Detected LiveContainer disabled-ModuleLoader marker (0x114514). Modules, spoof profiles, and debug hooks are bypassed."
            ))
        }

        // 5. Broken/jailbreak dylib links
        let broken = dylibs.filter(\.isPotentiallyBroken)
        if !broken.isEmpty {
            let names = broken.prefix(3).map { ($0.path as NSString).lastPathComponent }.joined(separator: ", ")
            findings.append(LCMachOCompatibilityFinding(
                id: "dylibs",
                severity: .warning,
                title: "\(broken.count) Dependency Warning\(broken.count == 1 ? "" : "s")",
                detail: "Inspect Linked Dylibs: \(names)\(broken.count > 3 ? "…" : "")."
            ))
        }

        // 6. Code signature
        if !codeSign.isSigned {
            findings.append(LCMachOCompatibilityFinding(
                id: "codesign",
                severity: .warning,
                title: "Unsigned Binary",
                detail: "No LC_CODE_SIGNATURE found. Sign with your certificate or LiveContainer's signer before launching."
            ))
        } else if let valid = codeSign.kernelSignatureValid {
            findings.append(LCMachOCompatibilityFinding(
                id: "codesign",
                severity: valid ? .ok : .warning,
                title: valid ? "Valid Device Code Signature" : "Code Signature Needs Re-signing",
                detail: valid
                    ? "Verified against this device's active signing identity\(codeSign.teamIdentifier.map { " (Team \($0))" } ?? "")."
                    : "Current signature does not match LiveContainer's active certificate. Use Re-sign if launch fails."
            ))
        } else if codeSign.isAdHoc {
            findings.append(LCMachOCompatibilityFinding(
                id: "codesign",
                severity: .warning,
                title: "Ad-Hoc Signed",
                detail: "Contains an ad-hoc code directory without a CMS certificate chain."
            ))
        }

        return findings
    }
}
