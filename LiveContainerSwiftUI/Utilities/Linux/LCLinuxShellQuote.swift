//  LCLinuxShellQuote.swift
//  LiveContainerSwiftUI
//
//  One POSIX single-quote helper for every shell command sent into Linux guests.

import Foundation

enum LCLinuxShellQuote {
    nonisolated static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}
