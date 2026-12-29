//
//  LCLinuxWorkspaceManager+GuestFS.swift
//  LiveContainerSwiftUI
//
//  Guest filesystem operations: directory listing, bounded file reads (OOM-safe),
//  file writes, directory creation, deletion, and renaming.
//

import Foundation
import SwiptermKit

extension LCLinuxWorkspaceManager {

    // MARK: - Guest File System API

    func listGuestDirectory(
        path: String,
        containerId: String? = nil
    ) async throws -> [LCLinuxGuestFileEntry] {
        let normalized = Self.normalizeGuestPath(path)
        let quotedDir = LCLinuxShellQuote.quote(normalized)
        let script = """
        dir=\(quotedDir)
        [ -d "$dir" ] || { echo "Not a directory: $dir" >&2; exit 20; }
        has_stat=0
        command -v stat >/dev/null 2>&1 && has_stat=1
        prefix="${dir%/}"
        for p in "$prefix"/* "$prefix"/.[!.]* "$prefix"/..?*; do
          [ -e "$p" ] || [ -L "$p" ] || continue
          name="${p##*/}"
          is_sym=0; [ -L "$p" ] && is_sym=1
          is_dir=0; [ -d "$p" ] && is_dir=1
          if [ "$has_stat" = "1" ]; then
            meta=$(stat -c '%s|%Y|%A' "$p" 2>/dev/null || echo '0|0|----------')
          else
            meta='0|0|----------'
          fi
          printf '%s\\t%s\\t%s\\t%s\\n' "$is_dir" "$is_sym" "$meta" "$name"
        done
        """

        let result = try await exec(command: script, workingDirectory: "/", timeoutSeconds: 30, containerId: containerId)
        guard result.succeeded else {
            throw LCLinuxError.guestCommandFailed(command: "list \(normalized)", exitCode: result.exitCode, stderr: result.stderr)
        }

        var entries: [LCLinuxGuestFileEntry] = []
        for rawLine in result.stdout.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = rawLine.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count == 4 else { continue }
            let isDir = parts[0] == "1"
            let isSym = parts[1] == "1"
            let metaParts = parts[2].split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            let sizeBytes = metaParts.count > 0 ? (Int64(metaParts[0]) ?? 0) : 0
            let mtimeEpoch = metaParts.count > 1 ? (TimeInterval(metaParts[1]) ?? 0) : 0
            let permissions = metaParts.count > 2 ? String(metaParts[2]) : ""
            let name = String(parts[3])
            guard !name.isEmpty, name != ".", name != ".." else { continue }

            let fullPath = normalized == "/" ? "/\(name)" : "\(normalized)/\(name)"
            let modifiedDate: Date? = mtimeEpoch > 0 ? Date(timeIntervalSince1970: mtimeEpoch) : nil

            entries.append(LCLinuxGuestFileEntry(
                name: name,
                path: fullPath,
                isDirectory: isDir,
                isSymlink: isSym,
                sizeBytes: sizeBytes,
                permissions: permissions,
                modifiedDate: modifiedDate
            ))
        }

        entries.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return entries
    }

    func readGuestFile(
        path: String,
        maxBytes: Int = 512_000,
        containerId: String? = nil
    ) async throws -> Data {
        let rt = try await ensureRunningRuntime(containerId: containerId)
        let normalized = Self.normalizeGuestPath(path)
        let effectiveMaxBytes = maxBytes > 0 ? maxBytes : Self.defaultMaxGuestReadBytes

        let fileType = try await rt.fileSystem.stat(normalized)
        if fileType == .directory {
            throw LCLinuxError.guestCommandFailed(
                command: "read \(normalized)",
                exitCode: 21,
                stderr: "Is a directory: \(normalized)"
            )
        }

        let execDir = "/tmp/.lc_exec"
        let tempPath = "\(execDir)/read-\(UUID().uuidString.replacingOccurrences(of: "-", with: "")).bin"
        var tempCreated = false
        defer {
            if tempCreated {
                Task.detached(priority: .utility) {
                    try? await rt.fileSystem.removeFile(tempPath)
                }
            }
        }

        let needsDirectBoundedCopy = (fileType != .regular && fileType != .symbolicLink)
        let ddBlocks = max((effectiveMaxBytes + 65_535) / 65_536, 1)
        let probeScript: String
        if needsDirectBoundedCopy {
            probeScript = """
            [ -d "$1" ] && exit 21
            mkdir -p /tmp/.lc_exec 2>/dev/null
            (head -c \(effectiveMaxBytes) < "$1" > "$2" 2>/dev/null || dd if="$1" of="$2" bs=65536 count=\(ddBlocks) 2>/dev/null) && exit 42
            exit 1
            """
        } else {
            probeScript = """
            [ -d "$1" ] && exit 21
            sz=$(stat -L -c '%s' "$1" 2>/dev/null || ls -Ln -- "$1" 2>/dev/null | awk '{print $5}' || echo -1)
            case "$sz" in
              ''|*[!0-9]*)
                mkdir -p /tmp/.lc_exec 2>/dev/null
                (head -c \(effectiveMaxBytes) < "$1" > "$2" 2>/dev/null || dd if="$1" of="$2" bs=65536 count=\(ddBlocks) 2>/dev/null) && exit 42
                exit 0
                ;;
            esac
            if [ "$sz" -gt \(effectiveMaxBytes) ]; then
              mkdir -p /tmp/.lc_exec 2>/dev/null
              (head -c \(effectiveMaxBytes) < "$1" > "$2" 2>/dev/null || dd if="$1" of="$2" bs=65536 count=\(ddBlocks) 2>/dev/null) && exit 42
              exit 1
            fi
            exit 0
            """
        }

        let probeConfig = LinuxProcess.Configuration(
            executablePath: "/bin/sh",
            arguments: ["-c", probeScript, "--", normalized, tempPath],
            environment: ["PATH": Self.basePathEnv],
            workingDirectory: "/",
            standardInput: .null,
            standardOutput: .null,
            standardError: .null
        )

        var useBoundedTemp = false
        if let proc = try? await rt.spawn(probeConfig) {
            let outcome = await waitForProcess(proc, timeoutSeconds: 15)
            if case .exited(42) = outcome.termination {
                useBoundedTemp = true
                tempCreated = true
            } else if case .exited(21) = outcome.termination {
                throw LCLinuxError.guestCommandFailed(
                    command: "read \(normalized)",
                    exitCode: 21,
                    stderr: "Is a directory: \(normalized)"
                )
            } else if needsDirectBoundedCopy || outcome.timedOut {
                throw LCLinuxError.guestCommandFailed(
                    command: "read \(normalized)",
                    exitCode: outcome.timedOut ? 124 : 1,
                    stderr: outcome.timedOut
                        ? "Timed out reading \(normalized)."
                        : "Failed bounded read of \(normalized)."
                )
            } else if case .exited(let code) = outcome.termination, code != 0 {
                throw LCLinuxError.guestCommandFailed(
                    command: "read \(normalized)",
                    exitCode: code,
                    stderr: "File exceeds \(effectiveMaxBytes) bytes and bounded read failed."
                )
            }
        }

        let data: Data
        if useBoundedTemp {
            data = try await rt.fileSystem.contents(of: tempPath)
            tempCreated = false
            try? await rt.fileSystem.removeFile(tempPath)
        } else {
            data = try await rt.fileSystem.contents(of: normalized)
        }

        if data.count > effectiveMaxBytes {
            return Data(data.prefix(effectiveMaxBytes))
        }
        return data
    }

    func writeGuestFile(
        path: String,
        data: Data,
        permissions: UInt32 = 0o644,
        containerId: String? = nil
    ) async throws {
        let rt = try await ensureRunningRuntime(containerId: containerId)
        let normalized = Self.normalizeGuestPath(path)
        let parent = (normalized as NSString).deletingLastPathComponent
        if !parent.isEmpty && parent != "/" {
            try? await rt.fileSystem.createDirectory(parent, permissions: 0o755, withIntermediateDirectories: true)
        }
        try await rt.fileSystem.writeFile(normalized, contents: data, permissions: permissions)
    }

    func createGuestDirectory(
        path: String,
        containerId: String? = nil
    ) async throws {
        let rt = try await ensureRunningRuntime(containerId: containerId)
        let normalized = Self.normalizeGuestPath(path)
        try await rt.fileSystem.createDirectory(normalized, permissions: 0o755, withIntermediateDirectories: true)
    }

    func deleteGuestPath(
        path: String,
        containerId: String? = nil
    ) async throws {
        let rt = try await ensureRunningRuntime(containerId: containerId)
        let normalized = Self.normalizeGuestPath(path)
        guard normalized != "/" else {
            throw LCLinuxError.guestCommandFailed(command: "rm /", exitCode: 1, stderr: "Refusing to delete root directory '/'.")
        }
        do {
            try await rt.fileSystem.removeFile(normalized)
        } catch {
            let result = try await execOnRuntime(
                rt,
                command: "rm -rf -- \(LCLinuxShellQuote.quote(normalized))",
                workingDirectory: "/",
                timeoutSeconds: 30
            )
            guard result.succeeded else {
                throw LCLinuxError.guestCommandFailed(command: "rm -rf \(normalized)", exitCode: result.exitCode, stderr: result.stderr)
            }
        }
    }

    func renameGuestPath(
        from oldPath: String,
        to newPath: String,
        containerId: String? = nil
    ) async throws {
        let rt = try await ensureRunningRuntime(containerId: containerId)
        let normalizedOld = Self.normalizeGuestPath(oldPath)
        let normalizedNew = Self.normalizeGuestPath(newPath)
        let result = try await execOnRuntime(
            rt,
            command: "mv -- \(LCLinuxShellQuote.quote(normalizedOld)) \(LCLinuxShellQuote.quote(normalizedNew))",
            workingDirectory: "/",
            timeoutSeconds: 30
        )
        guard result.succeeded else {
            throw LCLinuxError.guestCommandFailed(command: "mv \(normalizedOld) \(normalizedNew)", exitCode: result.exitCode, stderr: result.stderr)
        }
    }
}
