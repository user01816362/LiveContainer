//
//  LCLinuxColorHex.swift
//  LiveContainerSwiftUI
//
//  Shared SwiftUI Color hex initializer used by Ghostty terminal themes
//  and Linux Workspace settings previews.
//

import SwiftUI

extension Color {
    init(lcHex hex: String) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count >= 6,
              let value = UInt64(cleaned.prefix(6), radix: 16) else {
            self = .black
            return
        }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        self = Color(red: r, green: g, blue: b)
    }
}
