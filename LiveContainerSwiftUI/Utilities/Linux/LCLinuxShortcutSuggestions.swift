//  LCLinuxShortcutSuggestions.swift
//  LiveContainerSwiftUI
//
//  Suggests terminal shortcuts from the running Linux guest: SSH hosts in
//  ~/.ssh/config and installed coding agents on common PATH directories.

import Foundation
import SwiptermKit

@MainActor
enum LCLinuxShortcutSuggestions {
    static func suggestions() async -> [LCLinuxCommandShortcut] {
        let manager = LCLinuxWorkspaceManager.shared
        guard let runtime = manager.runtime else { return [] }
        var result: [LCLinuxCommandShortcut] = []
        let existing = Set(manager.preferences.shortcuts.map(\.name.lowercased()))

        if let sshConfig = try? await manager.readGuestFile(path: "/root/.ssh/config") {
            let text = String(data: sshConfig, encoding: .utf8) ?? ""
            for line in text.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.lowercased().hasPrefix("host ") else { continue }
                let host = trimmed.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !host.isEmpty, !host.contains("*"), !host.contains("?") else { continue }
                let name = "SSH \(host)"
                guard !existing.contains(name.lowercased()) else { continue }
                result.append(LCLinuxCommandShortcut(
                    name: name,
                    command: "ssh \(host)",
                    systemImage: "network",
                    workingDirectory: "/root"
                ))
            }
        }

        let directories = [
            "/usr/local/bin", "/usr/bin", "/opt/homebrew/bin",
            "/root/.local/bin", "/root/.bun/bin", "/root/.local/share/pnpm/bin"
        ]
        let agents: [(String, String)] = [
            ("claude", "sparkles"), ("codex", "cpu"), ("agy", "bolt.fill")
        ]
        for (binary, symbol) in agents {
            guard !existing.contains(binary) else { continue }
            for dir in directories {
                if (try? await runtime.fileSystem.stat("\(dir)/\(binary)")) != nil {
                    result.append(LCLinuxCommandShortcut(
                        name: binary,
                        command: binary,
                        systemImage: symbol,
                        workingDirectory: "/root"
                    ))
                    break
                }
            }
        }
        return result
    }
}
