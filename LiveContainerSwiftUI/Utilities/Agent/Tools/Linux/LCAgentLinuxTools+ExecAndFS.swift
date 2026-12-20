//
//  LCAgentLinuxTools+ExecAndFS.swift
//  LiveContainerSwiftUI
//
//  Headless Linux command execution (`linux_exec`) and guest filesystem
//  operations (`linux_fs`).
//

import Foundation
import SwiptermKit

extension LCAgentLinuxTools {
    // MARK: - 2. linux_exec

    @MainActor
    static func executeLinuxExec(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let command = trimmedArg(args, "command")
        guard !command.isEmpty else {
            return errorOutcome("Missing required parameter 'command' for linux_exec.")
        }

        let manager = LCLinuxWorkspaceManager.shared
        manager.ensureLoaded()

        guard let target = resolveContainer(args: args, manager: manager) else {
            return errorOutcome(noContainerGuidance(args: args, manager: manager))
        }

        let autoBoot = args["auto_boot"]?.boolValue ?? true
        let workingDirectory = nonEmptyArg(args, "working_directory")
        let requestedTimeout: Double = args["timeout_seconds"]?.doubleValue
            ?? args["timeout_seconds"]?.intValue.map(Double.init)
            ?? defaultExecTimeoutSeconds
        let timeoutSeconds = min(max(1, requestedTimeout), maxExecTimeoutSeconds)

        let needsBoot: Bool
        if case .running(let runningId) = manager.runtimeState {
            needsBoot = (runningId != target.id)
        } else {
            needsBoot = true
        }

        if needsBoot {
            guard autoBoot else {
                return errorOutcome("Linux OS '\(target.name)' (\(target.id)) is not running. Pass auto_boot=true or call linux_os_manage(action: 'start', container_id: '\(target.id)').")
            }
            progressHandler?("Booting \(target.name)…", "Auto-boot")
            do {
                try await manager.startOS(containerId: target.id)
            } catch {
                return errorOutcome("Failed to auto-boot Linux OS '\(target.name)': \(error.localizedDescription)")
            }
        }

        let previewCommand = truncateCharacters(LCAgentKeychain.scrubSecrets(from: command), limit: 64).0
        progressHandler?("Running in \(target.name)…", previewCommand)

        do {
            let result = try await manager.exec(
                command: command,
                workingDirectory: workingDirectory,
                timeoutSeconds: timeoutSeconds,
                containerId: target.id
            )

            let scrubbedStdout = LCAgentKeychain.scrubSecrets(from: result.stdout)
            let scrubbedStderr = LCAgentKeychain.scrubSecrets(from: result.stderr)
            let (clippedOut, outTruncated) = truncateCharacters(scrubbedStdout, limit: maxExecOutputChars)
            let (clippedErr, errTruncated) = truncateCharacters(scrubbedStderr, limit: maxExecOutputChars)

            var lines: [String] = [
                "Linux Exec Result (\(target.name)):",
                "- exit_code: \(result.exitCode)"
            ]
            if let sig = result.signal {
                lines.append("- signal: \(sig)")
            }
            lines.append(String(format: "- duration_seconds: %.2f", result.durationSeconds))
            lines.append("- timed_out: \(result.timedOut)")
            if let workingDirectory {
                lines.append("- working_directory: \(workingDirectory)")
            }

            if !clippedOut.isEmpty {
                lines.append("")
                lines.append("--- stdout ---")
                lines.append(clippedOut)
                if outTruncated {
                    lines.append("… [stdout truncated to \(maxExecOutputChars) chars of \(scrubbedStdout.count) chars]")
                }
            }
            if !clippedErr.isEmpty {
                lines.append("")
                lines.append("--- stderr ---")
                lines.append(clippedErr)
                if errTruncated {
                    lines.append("… [stderr truncated to \(maxExecOutputChars) chars of \(scrubbedStderr.count) chars]")
                }
            }
            if clippedOut.isEmpty && clippedErr.isEmpty {
                lines.append("- output: (empty)")
            }

            return scrubbedOutcome(lines.joined(separator: "\n"), isError: result.timedOut)
        } catch {
            return errorOutcome("linux_exec failed in '\(target.name)': \(error.localizedDescription)")
        }
    }

    // MARK: - 3. linux_fs

    @MainActor
    static func executeLinuxFS(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action' for linux_fs. Allowed: list, read, write, mkdir, rename, delete.")
        }

        let manager = LCLinuxWorkspaceManager.shared
        manager.ensureLoaded()

        guard let target = resolveContainer(args: args, manager: manager) else {
            return errorOutcome(noContainerGuidance(args: args, manager: manager))
        }

        switch action {
        case "list":
            let rawPath = trimmedArg(args, "path")
            let guestPath = rawPath.isEmpty ? "/" : rawPath
            guard isValidGuestPath(guestPath) else {
                return errorOutcome("Invalid guest Linux path '\(guestPath)'. Must be an absolute path starting with '/'.")
            }
            do {
                let entries = try await manager.listGuestDirectory(path: guestPath, containerId: target.id)
                let sorted = entries.sorted { lhs, rhs in
                    if lhs.isDirectory != rhs.isDirectory {
                        return lhs.isDirectory
                    }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
                var lines: [String] = [
                    "Guest Directory \(target.name):\(guestPath) (\(sorted.count) item(s)):"
                ]
                if sorted.isEmpty {
                    lines.append("(empty directory)")
                } else {
                    for entry in sorted {
                        let kind = entry.isSymlink ? "link" : (entry.isDirectory ? "dir " : "file")
                        let perms = entry.permissions.isEmpty ? "---------" : entry.permissions
                        let suffix = entry.isDirectory ? "/" : ""
                        let sizeCol = entry.isDirectory ? "" : " (\(formatBytes(entry.sizeBytes)))"
                        lines.append("- [\(kind)] \(perms) \(entry.path)\(suffix)\(sizeCol)")
                    }
                }
                return scrubbedOutcome(lines.joined(separator: "\n"))
            } catch {
                return errorOutcome("linux_fs(list) failed for '\(guestPath)': \(error.localizedDescription)")
            }

        case "read":
            let guestPath = trimmedArg(args, "path")
            guard isValidGuestPath(guestPath) else {
                return errorOutcome("Missing or invalid absolute guest Linux path 'path' for linux_fs(action: 'read').")
            }
            let maxBytes = min(max(256, args["max_bytes"]?.intValue ?? defaultGuestReadBytes), maxGuestReadBytes)
            do {
                let data = try await manager.readGuestFile(path: guestPath, maxBytes: maxBytes, containerId: target.id)
                if looksBinary(data) {
                    let previewHex = data.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
                    return scrubbedOutcome(
                        """
                        Guest File \(target.name):\(guestPath) appears to be binary:
                        - bytes_read: \(data.count) (\(formatBytes(Int64(data.count))))
                        - first_64_bytes_hex: \(previewHex)
                        """
                    )
                }
                let text = String(decoding: data, as: UTF8.self)
                let scrubbed = LCAgentKeychain.scrubSecrets(from: text)
                let (clipped, wasTruncated) = truncateCharacters(scrubbed, limit: maxExecOutputChars)
                var lines: [String] = [
                    "Guest File \(target.name):\(guestPath) (\(formatBytes(Int64(data.count))), \(data.count) bytes):",
                    "",
                    clipped
                ]
                if wasTruncated {
                    lines.append("\n… [truncated to \(maxExecOutputChars) chars of \(scrubbed.count) chars]")
                }
                return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
            } catch {
                return errorOutcome("linux_fs(read) failed for '\(guestPath)': \(error.localizedDescription)")
            }

        case "write":
            let guestPath = trimmedArg(args, "path")
            guard isValidGuestPath(guestPath), guestPath != "/" else {
                return errorOutcome("Missing or invalid absolute guest Linux file path 'path' for linux_fs(action: 'write').")
            }
            guard let rawContent = args["content"]?.stringValue else {
                return errorOutcome("Missing required parameter 'content' for linux_fs(action: 'write').")
            }
            let isBase64 = args["is_base64"]?.boolValue ?? false
            let payload: Data
            if isBase64 {
                let compact = rawContent.filter { !$0.isWhitespace && !$0.isNewline }
                guard let decoded = Data(base64Encoded: compact) else {
                    return errorOutcome("Invalid base64 payload in 'content' for linux_fs(action: 'write').")
                }
                payload = decoded
            } else {
                payload = Data(rawContent.utf8)
            }
            guard payload.count <= maxGuestWriteBytes else {
                return errorOutcome("Payload exceeds \(formatBytes(Int64(maxGuestWriteBytes))) limit (\(formatBytes(Int64(payload.count)))).")
            }

            let mode: UInt32
            if let permStr = nonEmptyArg(args, "permissions") {
                guard let parsed = parsePOSIXPermissions(permStr) else {
                    return errorOutcome("Invalid POSIX octal permissions '\(permStr)'. Example: '0644' or '0755'.")
                }
                mode = parsed
            } else if let permInt = args["permissions"]?.intValue, (0...0o7777).contains(permInt) {
                mode = UInt32(permInt)
            } else {
                mode = 0o644
            }

            progressHandler?("Writing guest file…", guestPath)
            do {
                try await manager.writeGuestFile(
                    path: guestPath,
                    data: payload,
                    permissions: mode,
                    containerId: target.id
                )
                return scrubbedOutcome(
                    """
                    Wrote guest file \(target.name):\(guestPath):
                    - bytes_written: \(payload.count) (\(formatBytes(Int64(payload.count))))
                    - permissions: \(String(format: "0%03o", mode))
                    """
                )
            } catch {
                return errorOutcome("linux_fs(write) failed for '\(guestPath)': \(error.localizedDescription)")
            }

        case "mkdir":
            let guestPath = trimmedArg(args, "path")
            guard isValidGuestPath(guestPath), guestPath != "/" else {
                return errorOutcome("Missing or invalid absolute guest Linux directory path 'path' for linux_fs(action: 'mkdir').")
            }
            do {
                try await manager.createGuestDirectory(path: guestPath, containerId: target.id)
                return scrubbedOutcome("Created guest directory \(target.name):\(guestPath).")
            } catch {
                return errorOutcome("linux_fs(mkdir) failed for '\(guestPath)': \(error.localizedDescription)")
            }

        case "rename":
            let oldPath = trimmedArg(args, "old_path")
            let newPath = trimmedArg(args, "new_path")
            guard isValidGuestPath(oldPath), oldPath != "/" else {
                return errorOutcome("Missing or invalid absolute guest path 'old_path' for linux_fs(action: 'rename').")
            }
            guard isValidGuestPath(newPath), newPath != "/" else {
                return errorOutcome("Missing or invalid absolute guest path 'new_path' for linux_fs(action: 'rename').")
            }
            do {
                try await manager.renameGuestPath(from: oldPath, to: newPath, containerId: target.id)
                return scrubbedOutcome("Renamed guest path in \(target.name): '\(oldPath)' -> '\(newPath)'.")
            } catch {
                return errorOutcome("linux_fs(rename) failed: \(error.localizedDescription)")
            }

        case "delete":
            guard args["confirm"]?.boolValue == true else {
                return errorOutcome("Deleting a guest Linux path is destructive and requires explicit confirm=true.")
            }
            let guestPath = trimmedArg(args, "path")
            guard isValidGuestPath(guestPath), guestPath != "/" else {
                return errorOutcome("Missing or invalid absolute guest path 'path' for linux_fs(action: 'delete'). Deleting '/' is blocked.")
            }
            progressHandler?("Deleting guest path…", guestPath)
            do {
                try await manager.deleteGuestPath(path: guestPath, containerId: target.id)
                return scrubbedOutcome("Deleted guest path \(target.name):\(guestPath).")
            } catch {
                return errorOutcome("linux_fs(delete) failed for '\(guestPath)': \(error.localizedDescription)")
            }

        default:
            return errorOutcome("Unknown linux_fs action '\(action)'. Allowed: list, read, write, mkdir, rename, delete.")
        }
    }
}
