//
//  LCLinuxModels.swift
//  LiveContainerSwiftUI
//
//  Core Sendable, Codable models for LiveContainer's on-device Linux OS engine,
//  distro catalog, software presets, host mounts, terminal preferences, and GitHub auth.
//

import Foundation

// MARK: - Linux Distro Catalog

enum LCLinuxDistroID: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case alpine
    case debian
    case ubuntu
    case arch
    case fedora
    case voidLinux
    case kali
    case nixos
    case customOCI
    case customArchive

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .alpine:
            return "Alpine Linux"
        case .debian:
            return "Debian Trixie"
        case .ubuntu:
            return "Ubuntu 24.04 LTS"
        case .arch:
            return "Arch Linux"
        case .fedora:
            return "Fedora 42"
        case .voidLinux:
            return "Void Linux"
        case .kali:
            return "Kali Linux"
        case .nixos:
            return "NixOS"
        case .customOCI:
            return "Custom OCI Image"
        case .customArchive:
            return "Imported Archive"
        }
    }

    var subtitle: String {
        switch self {
        case .alpine:
            return "Ultra-lightweight musl Linux with apk (~4 MB)"
        case .debian:
            return "Stable glibc Debian base with full apt ecosystem"
        case .ubuntu:
            return "Ubuntu Noble LTS with apt and broad tooling"
        case .arch:
            return "Rolling-release Linux with pacman"
        case .fedora:
            return "Modern Red Hat community distro with dnf"
        case .voidLinux:
            return "Independent glibc Linux with xbps"
        case .kali:
            return "Security & reverse-engineering Debian rolling base"
        case .nixos:
            return "Declarative Linux with Nix package manager"
        case .customOCI:
            return "Pull any arm64/linux OCI container image"
        case .customArchive:
            return "Import a local rootfs or OCI tar archive"
        }
    }

    var recommendedBadge: String? {
        switch self {
        case .alpine:
            return "Recommended · Fastest & Lightest"
        case .debian:
            return "Recommended · Full glibc"
        default:
            return nil
        }
    }

    var isRecommended: Bool {
        recommendedBadge != nil
    }

    var defaultOCIReference: String {
        switch self {
        case .alpine:
            return "docker.io/library/alpine:3.22"
        case .debian:
            return "docker.io/library/debian:trixie-slim"
        case .ubuntu:
            return "docker.io/library/ubuntu:24.04"
        case .arch:
            return "docker.io/library/archlinux:latest"
        case .fedora:
            return "docker.io/library/fedora:42"
        case .voidLinux:
            return "ghcr.io/void-linux/void-glibc:latest"
        case .kali:
            return "docker.io/kalilinux/kali-rolling:latest"
        case .nixos:
            return "docker.io/nixos/nix:latest"
        case .customOCI:
            return ""
        case .customArchive:
            return ""
        }
    }

    var defaultShellPath: String {
        switch self {
        case .alpine:
            return "/bin/sh"
        case .debian, .ubuntu, .arch, .fedora, .kali:
            return "/bin/bash"
        case .voidLinux, .nixos, .customOCI, .customArchive:
            return "/bin/sh"
        }
    }

    var packageManagerName: String {
        switch self {
        case .alpine:
            return "apk"
        case .debian, .ubuntu, .kali:
            return "apt"
        case .arch:
            return "pacman"
        case .fedora:
            return "dnf"
        case .voidLinux:
            return "xbps"
        case .nixos:
            return "nix"
        case .customOCI:
            return "OCI"
        case .customArchive:
            return "Archive"
        }
    }

    var approximateDownloadMB: Int {
        switch self {
        case .alpine:
            return 4
        case .debian:
            return 28
        case .ubuntu:
            return 30
        case .arch:
            return 165
        case .fedora:
            return 65
        case .voidLinux:
            return 35
        case .kali:
            return 50
        case .nixos:
            return 220
        case .customOCI, .customArchive:
            return 0
        }
    }

    var systemImage: String {
        switch self {
        case .alpine:
            return "mountain.2.fill"
        case .debian:
            return "shippingbox.fill"
        case .ubuntu:
            return "circle.hexagongrid.fill"
        case .arch:
            return "triangle.fill"
        case .fedora:
            return "f.cursive.circle.fill"
        case .voidLinux:
            return "circle.dashed"
        case .kali:
            return "shield.lefthalf.filled"
        case .nixos:
            return "snowflake"
        case .customOCI:
            return "cube.transparent"
        case .customArchive:
            return "archivebox.fill"
        }
    }
}

// MARK: - Software Presets

enum LCLinuxSoftwarePreset: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case minimal
    case devGitHub
    case fullPolyglot

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .minimal:
            return "Minimal Base"
        case .devGitHub:
            return "Dev + GitHub CLI"
        case .fullPolyglot:
            return "Full Polyglot Toolchain"
        }
    }

    var shortDisplayName: String {
        switch self {
        case .minimal:
            return "Minimal"
        case .devGitHub:
            return "Dev + GH"
        case .fullPolyglot:
            return "Full Stack"
        }
    }

    var subtitle: String {
        switch self {
        case .minimal:
            return "Stock base image with fastest boot and lowest disk usage"
        case .devGitHub:
            return "git, GitHub CLI (gh), Python 3 + pip/venv, curl, jq, OpenSSH, bash"
        case .fullPolyglot:
            return "Dev + GitHub CLI plus Node.js, Python venv/pip, C/C++ build tools, clang, cmake, vim"
        }
    }

    /// Returns a shell command to install the preset packages on first boot for the given distro.
    func provisioningCommand(for distro: LCLinuxDistroID) -> String? {
        switch self {
        case .minimal:
            return nil

        case .devGitHub:
            switch distro {
            case .alpine:
                return "apk update && apk add --no-cache git github-cli python3 py3-pip curl jq openssh-client bash ca-certificates"
            case .debian, .ubuntu, .kali:
                return "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends git gh python3 python3-venv python3-pip curl jq openssh-client ca-certificates && rm -rf /var/lib/apt/lists/*"
            case .arch:
                return "pacman -Sy --noconfirm git github-cli python python-pip curl jq openssh ca-certificates"
            case .fedora:
                return "dnf install -y git gh python3 python3-pip curl jq openssh-clients ca-certificates && dnf clean all"
            case .voidLinux:
                return "xbps-install -Sy git github-cli python3 python3-pip curl jq openssh ca-certificates"
            case .nixos:
                return "nix-env -iA nixpkgs.git nixpkgs.gh nixpkgs.python3 nixpkgs.python3Packages.pip nixpkgs.curl nixpkgs.jq nixpkgs.openssh"
            case .customOCI, .customArchive:
                return """
                if command -v apk >/dev/null 2>&1; then
                  apk update && apk add --no-cache git github-cli python3 py3-pip curl jq openssh-client bash ca-certificates
                elif command -v apt-get >/dev/null 2>&1; then
                  apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends git gh python3 python3-venv python3-pip curl jq openssh-client ca-certificates && rm -rf /var/lib/apt/lists/*
                elif command -v dnf >/dev/null 2>&1; then
                  dnf install -y git gh python3 python3-pip curl jq openssh-clients ca-certificates && dnf clean all
                elif command -v pacman >/dev/null 2>&1; then
                  pacman -Sy --noconfirm git github-cli python python-pip curl jq openssh ca-certificates
                elif command -v xbps-install >/dev/null 2>&1; then
                  xbps-install -Sy git github-cli python3 python3-pip curl jq openssh ca-certificates
                fi
                """
            }

        case .fullPolyglot:
            switch distro {
            case .alpine:
                return "apk update && apk add --no-cache git github-cli python3 py3-pip nodejs npm build-base clang cmake curl jq openssh-client bash vim nano ca-certificates"
            case .debian, .ubuntu, .kali:
                return "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends git gh python3 python3-venv python3-pip nodejs npm build-essential clang cmake curl jq openssh-client vim nano ca-certificates && rm -rf /var/lib/apt/lists/*"
            case .arch:
                return "pacman -Sy --noconfirm git github-cli python python-pip nodejs npm base-devel clang cmake curl jq openssh vim nano ca-certificates"
            case .fedora:
                return "dnf install -y git gh python3 python3-pip nodejs npm gcc gcc-c++ make clang cmake curl jq openssh-clients vim nano ca-certificates && dnf clean all"
            case .voidLinux:
                return "xbps-install -Sy git github-cli python3 python3-pip nodejs base-devel clang cmake curl jq openssh vim nano ca-certificates"
            case .nixos:
                return "nix-env -iA nixpkgs.git nixpkgs.gh nixpkgs.python3 nixpkgs.python3Packages.pip nixpkgs.nodejs nixpkgs.clang nixpkgs.cmake nixpkgs.curl nixpkgs.jq nixpkgs.vim"
            case .customOCI, .customArchive:
                return """
                if command -v apk >/dev/null 2>&1; then
                  apk update && apk add --no-cache git github-cli python3 py3-pip nodejs npm build-base clang cmake curl jq openssh-client bash vim nano ca-certificates
                elif command -v apt-get >/dev/null 2>&1; then
                  apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends git gh python3 python3-venv python3-pip nodejs npm build-essential clang cmake curl jq openssh-client vim nano ca-certificates && rm -rf /var/lib/apt/lists/*
                elif command -v dnf >/dev/null 2>&1; then
                  dnf install -y git gh python3 python3-pip nodejs npm gcc gcc-c++ make clang cmake curl jq openssh-clients vim nano ca-certificates && dnf clean all
                elif command -v pacman >/dev/null 2>&1; then
                  pacman -Sy --noconfirm git github-cli python python-pip nodejs npm base-devel clang cmake curl jq openssh vim nano ca-certificates
                elif command -v xbps-install >/dev/null 2>&1; then
                  xbps-install -Sy git github-cli python3 python3-pip nodejs base-devel clang cmake curl jq openssh vim nano ca-certificates
                fi
                """
            }
        }
    }
}

// MARK: - Host Mounts & Command Shortcuts

struct LCLinuxHostMount: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var label: String
    var hostPath: String
    var guestPath: String
    var readOnly: Bool
    var enabled: Bool

    init(
        id: String = UUID().uuidString,
        label: String,
        hostPath: String,
        guestPath: String,
        readOnly: Bool = false,
        enabled: Bool = true
    ) {
        self.id = id
        self.label = label
        self.hostPath = hostPath
        self.guestPath = guestPath
        self.readOnly = readOnly
        self.enabled = enabled
    }
}

struct LCLinuxCommandShortcut: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var name: String
    var systemImage: String
    var workingDirectory: String
    var command: String

    init(
        id: String = UUID().uuidString,
        name: String,
        systemImage: String = "terminal",
        workingDirectory: String = "/root",
        command: String
    ) {
        self.id = id
        self.name = name
        self.systemImage = systemImage
        self.workingDirectory = workingDirectory
        self.command = command
    }

    static let defaults: [LCLinuxCommandShortcut] = [
        LCLinuxCommandShortcut(
            id: "shortcut-projects",
            name: "Projects",
            systemImage: "folder.fill",
            workingDirectory: "/mnt/projects",
            command: "ls -la /mnt/projects"
        ),
        LCLinuxCommandShortcut(
            id: "shortcut-git-status",
            name: "Git Status",
            systemImage: "arrow.triangle.branch",
            workingDirectory: "/mnt/projects",
            command: "git status"
        ),
        LCLinuxCommandShortcut(
            id: "shortcut-gh-auth",
            name: "GitHub Status",
            systemImage: "person.badge.key.fill",
            workingDirectory: "/root",
            command: "gh auth status || echo 'Install gh or sign in via Settings'"
        ),
        LCLinuxCommandShortcut(
            id: "shortcut-sysinfo",
            name: "System Info",
            systemImage: "cpu",
            workingDirectory: "/root",
            command: "uname -a && cat /etc/os-release 2>/dev/null | head -n 5 && df -h /"
        )
    ]
}

// MARK: - Container Record, Execution & Guest Files

struct LCLinuxContainerRecord: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var name: String
    var distro: LCLinuxDistroID
    var ociReference: String
    var softwarePreset: LCLinuxSoftwarePreset
    var memoryLimitMB: Int
    var cpuCount: Int
    var defaultShell: String
    var hostMounts: [LCLinuxHostMount]
    var createdAt: Date
    var lastBootedAt: Date?
    var diskBytes: Int64
    var isInstalled: Bool

    init(
        id: String = UUID().uuidString,
        name: String,
        distro: LCLinuxDistroID,
        ociReference: String,
        softwarePreset: LCLinuxSoftwarePreset = .devGitHub,
        memoryLimitMB: Int = 1024,
        cpuCount: Int = 2,
        defaultShell: String? = nil,
        hostMounts: [LCLinuxHostMount] = [],
        createdAt: Date = Date(),
        lastBootedAt: Date? = nil,
        diskBytes: Int64 = 0,
        isInstalled: Bool = false
    ) {
        self.id = id
        self.name = name
        self.distro = distro
        self.ociReference = ociReference
        self.softwarePreset = softwarePreset
        self.memoryLimitMB = memoryLimitMB
        self.cpuCount = cpuCount
        self.defaultShell = defaultShell ?? distro.defaultShellPath
        self.hostMounts = hostMounts
        self.createdAt = createdAt
        self.lastBootedAt = lastBootedAt
        self.diskBytes = diskBytes
        self.isInstalled = isInstalled
    }
}

struct LCLinuxExecResult: Sendable {
    let command: String
    let exitCode: Int32
    let signal: Int32?
    let stdout: String
    let stderr: String
    let durationSeconds: Double
    let timedOut: Bool

    var succeeded: Bool {
        !timedOut && exitCode == 0 && signal == nil
    }
}

struct LCLinuxGuestFileEntry: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let path: String
    let isDirectory: Bool
    let isSymlink: Bool
    let sizeBytes: Int64
    let permissions: String
    let modifiedDate: Date?

    init(
        id: String? = nil,
        name: String,
        path: String,
        isDirectory: Bool,
        isSymlink: Bool = false,
        sizeBytes: Int64 = 0,
        permissions: String = "",
        modifiedDate: Date? = nil
    ) {
        self.id = id ?? path
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.sizeBytes = sizeBytes
        self.permissions = permissions
        self.modifiedDate = modifiedDate
    }
}

// MARK: - Terminal Preferences & Runtime State

struct LCLinuxTerminalPreferences: Codable, Hashable, Sendable {
    var lightThemeName: String
    var darkThemeName: String
    var fontFamily: String
    var fontSize: Double
    var confirmMultilinePaste: Bool
    var showAccessoryBar: Bool
    var shortcuts: [LCLinuxCommandShortcut]

    init(
        lightThemeName: String = "GitHub Light Default",
        darkThemeName: String = "GitHub Dark Default",
        fontFamily: String = "SF Mono",
        fontSize: Double = 13.0,
        confirmMultilinePaste: Bool = true,
        showAccessoryBar: Bool = true,
        shortcuts: [LCLinuxCommandShortcut] = LCLinuxCommandShortcut.defaults
    ) {
        self.lightThemeName = lightThemeName
        self.darkThemeName = darkThemeName
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.confirmMultilinePaste = confirmMultilinePaste
        self.showAccessoryBar = showAccessoryBar
        self.shortcuts = shortcuts
    }

    static let defaultPreferences = LCLinuxTerminalPreferences()
}

enum LCLinuxRuntimeState: Equatable, Sendable {
    case stopped
    case provisioning(String, Double)
    case booting(String)
    case running(containerId: String)
    case stopping
    case failed(String)

    var isRunning: Bool {
        if case .running = self {
            return true
        }
        return false
    }

    var statusText: String {
        switch self {
        case .stopped:
            return "Stopped"
        case .provisioning(let message, let progress):
            let pct = Int((min(max(progress, 0), 1) * 100).rounded())
            return "\(message) (\(pct)%)"
        case .booting(let message):
            return message
        case .running:
            return "Running"
        case .stopping:
            return "Stopping…"
        case .failed(let message):
            return "Failed: \(message)"
        }
    }
}

// MARK: - GitHub Auth Models

struct LCGitHubUserProfile: Codable, Equatable, Sendable {
    let login: String
    let name: String?
    let email: String?
    let avatarURL: String?
    let htmlURL: String?

    init(
        login: String,
        name: String? = nil,
        email: String? = nil,
        avatarURL: String? = nil,
        htmlURL: String? = nil
    ) {
        self.login = login
        self.name = name
        self.email = email
        self.avatarURL = avatarURL
        self.htmlURL = htmlURL
    }
}

struct LCGitHubDeviceCodeChallenge: Sendable {
    let deviceCode: String
    let userCode: String
    let verificationURI: String
    let expiresIn: Int
    let interval: Int
}

// MARK: - Linux Workspace Errors

enum LCLinuxError: LocalizedError, Sendable {
    case containerNotFound(String)
    case containerNotInstalled(String)
    case noContainerConfigured
    case runtimeNotRunning
    case operationInProgress
    case invalidOCIReference(String)
    case fontRegistrationFailed(String)
    case guestCommandFailed(command: String, exitCode: Int32, stderr: String)
    case githubNotAuthenticated
    case githubAuthFailed(String)
    case githubDeviceFlowExpired
    case githubDeviceFlowDenied
    case githubDeviceFlowCancelled
    case githubAPIError(Int, String)

    var errorDescription: String? {
        switch self {
        case .containerNotFound(let id):
            return "Linux system '\(id)' could not be found."
        case .containerNotInstalled(let name):
            return "Linux system '\(name)' is not installed on disk."
        case .noContainerConfigured:
            return "No Linux system is installed. Install Alpine or Debian from Systems first."
        case .runtimeNotRunning:
            return "The Linux OS is not currently running."
        case .operationInProgress:
            return "Another Linux workspace operation is already in progress."
        case .invalidOCIReference(let reference):
            return "Invalid OCI image reference: '\(reference)'."
        case .fontRegistrationFailed(let detail):
            return "Failed to register font: \(detail)"
        case .guestCommandFailed(_, let exitCode, let stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "Linux command failed with exit code \(exitCode)."
            }
            return "Linux command failed (exit \(exitCode)): \(trimmed)"
        case .githubNotAuthenticated:
            return "Not signed into GitHub. Add a Personal Access Token or complete Device Flow in Linux Settings."
        case .githubAuthFailed(let detail):
            return "GitHub authentication failed: \(detail)"
        case .githubDeviceFlowExpired:
            return "GitHub device code expired before authorization completed."
        case .githubDeviceFlowDenied:
            return "GitHub authorization was denied."
        case .githubDeviceFlowCancelled:
            return "GitHub device authorization was cancelled."
        case .githubAPIError(let status, let detail):
            return "GitHub API returned HTTP \(status): \(detail)"
        }
    }
}
