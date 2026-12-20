//
//  Color+Hex.swift
//  LiveContainerSwiftUI
//
//  Unified SwiftUI Color hex initializers shared across AltStore sources,
//  Ghostty terminal themes, and Linux Workspace previews.
//

import SwiftUI

extension Color {
    /// Initializes a `Color` from a 3-, 6-, or 8-digit RGB/RGBA hex string (with optional `#` prefix).
    init?(hexString: String) {
        var cleaned = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned = cleaned.replacingOccurrences(of: "#", with: "")

        if cleaned.count == 3 {
            var expanded = ""
            expanded.reserveCapacity(6)
            for character in cleaned {
                expanded.append(character)
                expanded.append(character)
            }
            cleaned = expanded
        }

        if cleaned.count == 6 {
            cleaned.append("FF")
        }

        guard cleaned.count == 8,
              let value = UInt64(cleaned, radix: 16) else {
            return nil
        }

        let red = Double((value & 0xFF00_0000) >> 24) / 255.0
        let green = Double((value & 0x00FF_0000) >> 16) / 255.0
        let blue = Double((value & 0x0000_FF00) >> 8) / 255.0
        let alpha = Double(value & 0x0000_00FF) / 255.0

        self = Color(red: red, green: green, blue: blue, opacity: alpha)
    }

    /// Initializes a `Color` from a hex string, falling back to `fallback` if parsing fails.
    init(lcHex hex: String, fallback: Color = .black) {
        if let parsed = Color(hexString: hex) {
            self = parsed
            return
        }
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        if cleaned.count > 6,
           let parsedPrefix = Color(hexString: String(cleaned.prefix(6))) {
            self = parsedPrefix
            return
        }
        self = fallback
    }
}
