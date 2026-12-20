//
//  LCAgentPNGExportHelper.swift
//  LiveContainerSwiftUI
//
//  @3x PNG export helpers (via SwiftUI ImageRenderer), Builder file-opening
//  EnvironmentValues @Entry, and shared color / card utilities for native
//  iOS 27 AI Chat rich visualization blocks.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Environment Key for Builder File Navigation

private struct LCAgentOpenFileInBuilderKey: EnvironmentKey {
    static var defaultValue: ((String) -> Void)? { nil }
}

extension EnvironmentValues {
    var lcAgentOpenFileInBuilder: ((String) -> Void)? {
        get { self[LCAgentOpenFileInBuilderKey.self] }
        set { self[LCAgentOpenFileInBuilderKey.self] = newValue }
    }
}

// MARK: - Share Sheet Item

struct LCAgentPNGShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

// MARK: - @3x PNG Export Helper

@MainActor
enum LCAgentPNGExportHelper {
    /// Renders any SwiftUI view into a crisp `@3x` `UIImage` using `ImageRenderer`.
    static func renderPNG<V: View>(
        _ view: V,
        width: CGFloat = 390,
        scale: CGFloat = 3.0,
        colorScheme: ColorScheme? = nil
    ) -> UIImage? {
        let safeWidth = width.isFinite ? width : 390
        let safeScale = scale.isFinite ? scale : 3.0
        let clampedWidth = min(600, max(240, safeWidth))
        let clampedScale = min(3.0, max(1.0, safeScale))

        let preparedView = LCAgentPNGExportCanvasWrapper(
            width: clampedWidth,
            colorScheme: colorScheme
        ) {
            view
        }

        let renderer = ImageRenderer(content: preparedView)
        renderer.proposedSize = ProposedViewSize(width: clampedWidth, height: nil)
        renderer.scale = clampedScale
        renderer.isOpaque = false
        return renderer.uiImage
    }

    /// Copies a `UIImage` as lossless PNG data to `UIPasteboard.general`.
    @discardableResult
    static func copyPNGImage(_ image: UIImage) -> Bool {
        guard let data = image.pngData() else {
            return false
        }
        UIPasteboard.general.setData(data, forPasteboardType: UTType.png.identifier)
        return true
    }

    /// Renders the view at `@3x` and copies lossless PNG data to `UIPasteboard.general`.
    @discardableResult
    static func copyPNG<V: View>(
        _ view: V,
        width: CGFloat = 390,
        colorScheme: ColorScheme? = nil
    ) -> Bool {
        guard let image = renderPNG(view, width: width, scale: 3.0, colorScheme: colorScheme) else {
            return false
        }
        return copyPNGImage(image)
    }

    /// Writes a `UIImage` as a temporary PNG file suitable for `ActivityViewController`,
    /// pruning any stale temp exports older than 1 hour.
    static func writeTempPNGImage(
        _ image: UIImage,
        filename: String
    ) -> URL? {
        guard let data = image.pngData() else {
            return nil
        }

        let sanitizedBase = sanitizeFilename(filename)
        let finalName = sanitizedBase.lowercased().hasSuffix(".png")
            ? sanitizedBase
            : "\(sanitizedBase).png"

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LCAgentRichExports", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        pruneStaleExports(in: directory, olderThan: 3600)

        let uniquePrefix = String(UUID().uuidString.prefix(8))
        let fileURL = directory.appendingPathComponent("\(uniquePrefix)-\(finalName)")
        do {
            try data.write(to: fileURL, options: .atomic)
            return fileURL
        } catch {
            return nil
        }
    }

    /// Renders the view at `@3x` and writes a temporary PNG file suitable for `ActivityViewController`.
    static func writeTempPNG<V: View>(
        _ view: V,
        filename: String,
        width: CGFloat = 390,
        colorScheme: ColorScheme? = nil
    ) -> URL? {
        guard let image = renderPNG(view, width: width, scale: 3.0, colorScheme: colorScheme) else {
            return nil
        }
        return writeTempPNGImage(image, filename: filename)
    }

    nonisolated static func pruneStaleExports(in directory: URL, olderThan maxAge: TimeInterval = 3600) {
        guard let existing = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let cutoff = Date().addingTimeInterval(-maxAge)
        for fileURL in existing {
            if let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]),
               let modified = values.contentModificationDate,
               modified < cutoff {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    nonisolated static func removeTempFile(at url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }

    nonisolated static func sanitizeFilename(
        _ raw: String,
        fallback: String = "visualization",
        maxLength: Int = 64
    ) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let mapped = trimmed.unicodeScalars.map { scalar -> String in
            allowed.contains(scalar) ? String(scalar) : "-"
        }.joined()
        let collapsed = mapped
            .replacingOccurrences(of: "--+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return collapsed.isEmpty ? fallback : String(collapsed.prefix(max(8, maxLength)))
    }
}

private struct LCAgentPNGExportCanvasWrapper<Content: View>: View {
    let width: CGFloat
    let colorScheme: ColorScheme?
    @ViewBuilder let content: () -> Content

    var body: some View {
        let base = content()
            .frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxHeight: 2_400, alignment: .top)
            .clipped()

        if let colorScheme {
            base.environment(\.colorScheme, colorScheme)
        } else {
            base
        }
    }
}

// MARK: - Shared Rich Color Palette & CSS Parser

nonisolated struct LCAgentRGBA: Equatable, Sendable {
    let r: Double
    let g: Double
    let b: Double
    let a: Double

    var swiftUIColor: Color {
        Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }

    func withAlpha(_ alpha: Double) -> LCAgentRGBA {
        let product = a * alpha
        let safeAlpha = product.isFinite ? max(0, min(1, product)) : 0
        return LCAgentRGBA(r: r, g: g, b: b, a: safeAlpha)
    }
}

nonisolated enum LCAgentRichColorPalette {
    static let seriesColors: [Color] = [
        .blue,
        .teal,
        .purple,
        .orange,
        .pink,
        .green,
        .indigo,
        .mint,
        .cyan,
        .red
    ]

    static func seriesColor(at index: Int) -> Color {
        seriesColors[abs(index) % seriesColors.count]
    }

    static func resolveColor(_ raw: String?, fallback: Color = .accentColor) -> Color {
        guard let raw else { return fallback }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }

        switch trimmed.lowercased() {
        case "accent", "tint":
            return .accentColor
        case "primary":
            return .primary
        case "secondary":
            return .secondary
        case "blue", "info", "sky":
            return .blue
        case "green", "emerald", "success", "positive":
            return .green
        case "red", "rose", "danger", "error", "negative", "critical":
            return .red
        case "orange", "amber", "warning":
            return .orange
        case "yellow", "gold":
            return .yellow
        case "purple", "violet":
            return .purple
        case "indigo":
            return .indigo
        case "pink", "magenta":
            return .pink
        case "teal":
            return .teal
        case "cyan":
            return .cyan
        case "mint":
            return .mint
        case "brown":
            return .brown
        case "gray", "grey", "neutral", "slate":
            return .gray
        default:
            if let rgba = parseCSSColor(trimmed) {
                return rgba.swiftUIColor
            }
            return fallback
        }
    }

    nonisolated static func parseCSSColor(_ raw: String) -> LCAgentRGBA? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        if lower == "none" {
            return nil
        }
        if lower == "transparent" {
            return LCAgentRGBA(r: 0, g: 0, b: 0, a: 0)
        }

        if lower.hasPrefix("#") {
            return parseHexColor(String(lower.dropFirst()))
        }

        if lower.hasPrefix("rgba(") && lower.hasSuffix(")") {
            let inner = String(lower.dropFirst(5).dropLast())
            return parseRGBFunction(inner)
        }
        if lower.hasPrefix("rgb(") && lower.hasSuffix(")") {
            let inner = String(lower.dropFirst(4).dropLast())
            return parseRGBFunction(inner)
        }

        if let namedHex = cssNamedColors[lower] {
            return parseHexColor(namedHex)
        }

        return nil
    }

    private nonisolated static func parseHexColor(_ hex: String) -> LCAgentRGBA? {
        let chars = Array(hex)
        func hexVal(_ c: Character) -> Double? {
            guard let v = Int(String(c), radix: 16) else { return nil }
            return Double(v)
        }
        func pairVal(_ a: Character, _ b: Character) -> Double? {
            guard let v = Int(String([a, b]), radix: 16) else { return nil }
            return Double(v) / 255.0
        }

        switch chars.count {
        case 3:
            guard let r = hexVal(chars[0]), let g = hexVal(chars[1]), let b = hexVal(chars[2]) else { return nil }
            return LCAgentRGBA(r: r / 15.0, g: g / 15.0, b: b / 15.0, a: 1.0)
        case 4:
            guard let r = hexVal(chars[0]), let g = hexVal(chars[1]), let b = hexVal(chars[2]), let a = hexVal(chars[3]) else { return nil }
            return LCAgentRGBA(r: r / 15.0, g: g / 15.0, b: b / 15.0, a: a / 15.0)
        case 6:
            guard let r = pairVal(chars[0], chars[1]), let g = pairVal(chars[2], chars[3]), let b = pairVal(chars[4], chars[5]) else { return nil }
            return LCAgentRGBA(r: r, g: g, b: b, a: 1.0)
        case 8:
            guard let r = pairVal(chars[0], chars[1]), let g = pairVal(chars[2], chars[3]), let b = pairVal(chars[4], chars[5]), let a = pairVal(chars[6], chars[7]) else { return nil }
            return LCAgentRGBA(r: r, g: g, b: b, a: a)
        default:
            return nil
        }
    }

    private nonisolated static func parseRGBFunction(_ inner: String) -> LCAgentRGBA? {
        // Supports comma-separated ("255, 128, 0, 0.5") and CSS4 space/slash ("255 128 0 / 50%").
        let normalized = inner
            .replacingOccurrences(of: "/", with: " ")
            .replacingOccurrences(of: ",", with: " ")
        let tokens = normalized.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard tokens.count >= 3 else { return nil }

        func parseChannel(_ token: String) -> Double? {
            if token.hasSuffix("%"), let pct = Double(token.dropLast()), pct.isFinite {
                return max(0, min(1, pct / 100.0))
            }
            guard let val = Double(token), val.isFinite else { return nil }
            return max(0, min(1, val / 255.0))
        }

        func parseAlpha(_ token: String) -> Double? {
            if token.hasSuffix("%"), let pct = Double(token.dropLast()), pct.isFinite {
                return max(0, min(1, pct / 100.0))
            }
            guard let val = Double(token), val.isFinite else { return nil }
            return max(0, min(1, val))
        }

        guard let r = parseChannel(tokens[0]),
              let g = parseChannel(tokens[1]),
              let b = parseChannel(tokens[2]) else {
            return nil
        }
        let a = tokens.count >= 4 ? (parseAlpha(tokens[3]) ?? 1.0) : 1.0
        return LCAgentRGBA(r: r, g: g, b: b, a: a)
    }

    private nonisolated static let cssNamedColors: [String: String] = [
        "aliceblue": "f0f8ff", "antiquewhite": "faebd7", "aqua": "00ffff", "aquamarine": "7fffd4",
        "azure": "f0ffff", "beige": "f5f5dc", "bisque": "ffe4c4", "black": "000000",
        "blanchedalmond": "ffebcd", "blue": "0000ff", "blueviolet": "8a2be2", "brown": "a52a2a",
        "burlywood": "deb887", "cadetblue": "5f9ea0", "chartreuse": "7fff00", "chocolate": "d2691e",
        "coral": "ff7f50", "cornflowerblue": "6495ed", "cornsilk": "fff8dc", "crimson": "dc143c",
        "cyan": "00ffff", "darkblue": "00008b", "darkcyan": "008b8b", "darkgoldenrod": "b8860b",
        "darkgray": "a9a9a9", "darkgreen": "006400", "darkgrey": "a9a9a9", "darkkhaki": "bdb76b",
        "darkmagenta": "8b008b", "darkolivegreen": "556b2f", "darkorange": "ff8c00", "darkorchid": "9932cc",
        "darkred": "8b0000", "darksalmon": "e9967a", "darkseagreen": "8fbc8f", "darkslateblue": "483d8b",
        "darkslategray": "2f4f4f", "darkslategrey": "2f4f4f", "darkturquoise": "00ced1", "darkviolet": "9400d3",
        "deeppink": "ff1493", "deepskyblue": "00bfff", "dimgray": "696969", "dimgrey": "696969",
        "dodgerblue": "1e90ff", "firebrick": "b22222", "floralwhite": "fffaf0", "forestgreen": "228b22",
        "fuchsia": "ff00ff", "gainsboro": "dcdcdc", "ghostwhite": "f8f8ff", "gold": "ffd700",
        "goldenrod": "daa520", "gray": "808080", "green": "008000", "greenyellow": "adff2f",
        "grey": "808080", "honeydew": "f0fff0", "hotpink": "ff69b4", "indianred": "cd5c5c",
        "indigo": "4b0082", "ivory": "fffff0", "khaki": "f0e68c", "lavender": "e6e6fa",
        "lavenderblush": "fff0f5", "lawngreen": "7cfc00", "lemonchiffon": "fffacd", "lightblue": "add8e6",
        "lightcoral": "f08080", "lightcyan": "e0ffff", "lightgoldenrodyellow": "fafad2", "lightgray": "d3d3d3",
        "lightgreen": "90ee90", "lightgrey": "d3d3d3", "lightpink": "ffb6c1", "lightsalmon": "ffa07a",
        "lightseagreen": "20b2aa", "lightskyblue": "87cefa", "lightslategray": "778899", "lightslategrey": "778899",
        "lightsteelblue": "b0c4de", "lightyellow": "ffffe0", "lime": "00ff00", "limegreen": "32cd32",
        "linen": "faf0e6", "magenta": "ff00ff", "maroon": "800000", "mediumaquamarine": "66cdaa",
        "mediumblue": "0000cd", "mediumorchid": "ba55d3", "mediumpurple": "9370db", "mediumseagreen": "3cb371",
        "mediumslateblue": "7b68ee", "mediumspringgreen": "00fa9a", "mediumturquoise": "48d1cc",
        "mediumvioletred": "c71585", "midnightblue": "191970", "mintcream": "f5fffa", "mistyrose": "ffe4e1",
        "moccasin": "ffe4b5", "navajowhite": "ffdead", "navy": "000080", "oldlace": "fdf5e6",
        "olive": "808000", "olivedrab": "6b8e23", "orange": "ffa500", "orangered": "ff4500",
        "orchid": "da70d6", "palegoldenrod": "eee8aa", "palegreen": "98fb98", "paleturquoise": "afeeee",
        "palevioletred": "db7093", "papayawhip": "ffefd5", "peachpuff": "ffdab9", "peru": "cd853f",
        "pink": "ffc0cb", "plum": "dda0dd", "powderblue": "b0e0e6", "purple": "800080",
        "rebeccapurple": "663399", "red": "ff0000", "rosybrown": "bc8f8f", "royalblue": "4169e1",
        "saddlebrown": "8b4513", "salmon": "fa8072", "sandybrown": "f4a460", "seagreen": "2e8b57",
        "seashell": "fff5ee", "sienna": "a0522d", "silver": "c0c0c0", "skyblue": "87ceeb",
        "slateblue": "6a5acd", "slategray": "708090", "slategrey": "708090", "snow": "fffafa",
        "springgreen": "00ff7f", "steelblue": "4682b4", "tan": "d2b48c", "teal": "008080",
        "thistle": "d8bfd8", "tomato": "ff6347", "turquoise": "40e0d0", "violet": "ee82ee",
        "wheat": "f5deb3", "white": "ffffff", "whitesmoke": "f5f5f5", "yellow": "ffff00",
        "yellowgreen": "9acd32"
    ]
}

// MARK: - Shared Rich Card Surface & Chrome

private struct LCRichCardSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                shape.fill(Color(uiColor: .secondarySystemGroupedBackground))
            }
            .overlay {
                shape.strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
            }
    }
}

extension View {
    func lcRichCardSurface(cornerRadius: CGFloat = 16) -> some View {
        modifier(LCRichCardSurfaceModifier(cornerRadius: cornerRadius))
    }
}

struct LCAgentRichIconButton: View {
    let systemImage: String
    let accessibilityLabel: String
    var tint: Color = .secondary
    var isActive: Bool = false
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isActive ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(tint))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 28, height: 28)
                .background {
                    if isActive {
                        Circle()
                            .fill(Color.accentColor.opacity(0.14))
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityLabel(accessibilityLabel)
    }
}

struct LCAgentRichStreamingCard: View {
    let badge: String
    let systemImage: String
    let statusText: String
    var tint: Color = .accentColor

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                LCStatusPill(text: badge, systemImage: systemImage, tint: tint)
                Spacer(minLength: 8)
                ProgressView()
                    .controlSize(.mini)
            }

            HStack(spacing: 8) {
                Text(statusText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
        }
        .padding(14)
        .lcRichCardSurface()
    }
}

/// Solid card wrapper used only when snapshotting a rich block into a `@3x` PNG
/// (because `ImageRenderer` omits backdrop blur effects).
struct LCAgentRichExportCard<Content: View>: View {
    let title: String?
    let subtitle: String?
    let badge: String
    let badgeIcon: String
    var badgeTint: Color = .accentColor
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    if let title = LCAgentDisplayHelpers.nonEmpty(title) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    if let subtitle = LCAgentDisplayHelpers.nonEmpty(subtitle) {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                LCStatusPill(text: badge, systemImage: badgeIcon, tint: badgeTint)
            }

            content()
        }
        .padding(16)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        }
        .padding(10)
        .background(Color(uiColor: .systemGroupedBackground))
    }
}
