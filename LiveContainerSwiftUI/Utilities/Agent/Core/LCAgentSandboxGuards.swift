//
//  LCAgentSandboxGuards.swift
//  LiveContainerSwiftUI
//
//  Unified path-traversal, symlink-escape, single-component, and credential
//  file guardrails shared across LiveContainer AI Agent tools.
//

import Foundation

enum LCAgentSandboxError: LocalizedError, Sendable {
    case rootNotFound(String)
    case unsafeRelativePath(String)
    case symlinkBlocked(String)
    case escapesRoot(String)

    var errorDescription: String? {
        switch self {
        case .rootNotFound(let detail):
            return "Sandbox root directory does not exist: '\(detail)'."
        case .unsafeRelativePath(let path):
            return "Blocked unsafe or invalid relative path '\(path)'."
        case .symlinkBlocked(let path):
            return "Blocked symbolic link while resolving path '\(path)'."
        case .escapesRoot(let path):
            return "Blocked path escaping sandbox root: '\(path)'."
        }
    }
}

enum LCAgentSandboxGuards {
    /// Returns `true` iff `value` is a single safe path component with no traversal,
    /// path separators, NUL bytes, or leading/trailing whitespace.
    static func isSafeSingleComponent(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
            && trimmed == value
            && trimmed != "."
            && trimmed != ".."
            && !trimmed.contains("/")
            && !trimmed.contains("\\")
            && !trimmed.contains("\0")
    }

    /// Returns `true` iff the canonicalized `url` resides strictly inside `root`
    /// (or equals `root` when `allowRoot` is `true`).
    static func isInside(_ url: URL, root: URL, allowRoot: Bool = false) -> Bool {
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalTarget = url.resolvingSymlinksInPath().standardizedFileURL.path
        if allowRoot && canonicalTarget == canonicalRoot {
            return true
        }
        let prefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        return canonicalTarget.hasPrefix(prefix)
    }

    /// Resolves `relativePath` under `rootURL`, blocking absolute paths, `..` traversal,
    /// NUL/backslash injection, and any intermediate or terminal symbolic link escape.
    static func resolveSafeRelativePath(
        _ relativePath: String,
        under rootURL: URL,
        allowEmpty: Bool = false
    ) throws -> URL {
        let fm = FileManager.default
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw LCAgentSandboxError.rootNotFound(rootURL.lastPathComponent)
        }

        let canonicalRootURL = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let canonicalRootPath = canonicalRootURL.path
        let rootPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"

        var trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") && trimmed.count > 1 {
            trimmed.removeLast()
        }

        if allowEmpty && (trimmed.isEmpty || trimmed == ".") {
            return canonicalRootURL
        }

        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw LCAgentSandboxError.unsafeRelativePath(relativePath)
        }

        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else {
            throw LCAgentSandboxError.unsafeRelativePath(relativePath)
        }

        var cursor = canonicalRootURL
        for comp in components {
            guard !comp.isEmpty, comp != ".", comp != ".." else {
                throw LCAgentSandboxError.unsafeRelativePath(relativePath)
            }
            cursor.appendPathComponent(comp)
            if let values = try? cursor.resourceValues(forKeys: [.isSymbolicLinkKey]),
               values.isSymbolicLink == true {
                throw LCAgentSandboxError.symlinkBlocked(relativePath)
            }
            if fm.fileExists(atPath: cursor.path) {
                let resolvedStep = cursor.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolvedStep.hasPrefix(rootPrefix) else {
                    throw LCAgentSandboxError.escapesRoot(relativePath)
                }
            }
        }

        let finalURL = cursor.resolvingSymlinksInPath().standardizedFileURL
        guard finalURL.path.hasPrefix(rootPrefix), finalURL.path != canonicalRootPath else {
            throw LCAgentSandboxError.escapesRoot(relativePath)
        }
        return finalURL
    }

    /// Returns `true` if `name` matches a prohibited signing certificate or credential filename.
    static func isBlockedCredentialFileName(_ name: String) -> Bool {
        let lower = name.lowercased()
        let ext = (lower as NSString).pathExtension
        if ext == "p12" || ext == "pfx" {
            return true
        }
        return lower == "pass.txt"
            || lower.hasPrefix("certpassword")
            || lower.hasPrefix("cert_password")
            || lower.hasPrefix("certificatepassword")
    }

    /// Returns `true` if `url` (or its symlink-resolved target) references a prohibited
    /// signing certificate or credential file.
    static func isBlockedCredentialFile(_ url: URL) -> Bool {
        let candidates = [url, url.resolvingSymlinksInPath().standardizedFileURL]
        for candidate in candidates {
            if isBlockedCredentialFileName(candidate.lastPathComponent) {
                return true
            }
        }
        return false
    }
}
