//
//  LCAgentRichBlockCard.swift
//  LiveContainerSwiftUI
//
//  Shared Liquid Glass card shell, Preview | Code segmented switcher,
//  unified @3x PNG Copy/Share actions, and tolerant JSON helpers for all
//  AI Chat rich visualization blocks (Charts, Generative UI, SVG, HTML/JS).
//

import SwiftUI
import UIKit

// MARK: - Display Mode

enum LCAgentRichDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case preview
    case code

    var id: String { rawValue }

    var label: String {
        switch self {
        case .preview: return "Preview"
        case .code: return "Code"
        }
    }
}

// MARK: - Consolidated Tolerant JSON Helpers

nonisolated enum LCAgentRichJSONHelpers {
    static let maxNumberMagnitude = 1e15

    static func safeInt(_ value: Double) -> Int? {
        guard value.isFinite, value >= Double(Int.min), value < Double(Int.max) else {
            return nil
        }
        return Int(value)
    }

    static func validatedNumber(_ value: Double) -> Double? {
        guard value.isFinite, abs(value) <= maxNumberMagnitude else {
            return nil
        }
        return value
    }

    static func stringValue(_ value: LCJSONValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case .string(let s):
            return s
        case .int(let i):
            return String(i)
        case .double(let d):
            guard d.isFinite else { return nil }
            if d.rounded() == d, let intVal = safeInt(d) {
                return String(intVal)
            }
            return String(d)
        case .bool(let b):
            return b ? "true" : "false"
        default:
            return nil
        }
    }

    static func nonEmptyString(_ value: LCJSONValue?) -> String? {
        guard let str = stringValue(value) else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func doubleValue(_ value: LCJSONValue?) -> Double? {
        guard let value else { return nil }
        switch value {
        case .double(let d):
            return validatedNumber(d)
        case .int(let i):
            return validatedNumber(Double(i))
        case .string(let s):
            let cleaned = s
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: ",", with: "")
                .replacingOccurrences(of: "%", with: "")
                .replacingOccurrences(of: "$", with: "")
            guard let parsed = Double(cleaned) else { return nil }
            return validatedNumber(parsed)
        default:
            return nil
        }
    }

    static func boolValue(_ value: LCJSONValue?) -> Bool? {
        guard let value else { return nil }
        switch value {
        case .bool(let b):
            return b
        case .int(let i):
            return i != 0
        case .string(let s):
            switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes":
                return true
            case "false", "0", "no":
                return false
            default:
                return nil
            }
        default:
            return nil
        }
    }

    static func arrayValue(_ value: LCJSONValue?) -> [LCJSONValue]? {
        guard case .array(let array) = value else { return nil }
        return array
    }

    static func dictValue(_ value: LCJSONValue?) -> [String: LCJSONValue]? {
        guard case .object(let dict) = value else { return nil }
        return dict
    }
}

// MARK: - Shared Rich Block Card Shell

struct LCAgentRichBlockCard<PreviewContent: View, ExtraControls: View>: View {
    let badge: String
    let badgeIcon: String?
    let badgeTint: Color
    let title: String?
    let subtitle: String?
    let rawLanguage: String
    let rawSource: String
    let isClosed: Bool
    let exportFilename: String
    let syncImageProvider: (() -> UIImage?)?
    let asyncImageProvider: (@MainActor () async -> UIImage?)?
    let extraControls: () -> ExtraControls
    let previewContent: () -> PreviewContent

    @State private var displayMode: LCAgentRichDisplayMode
    @State private var copyTick = 0
    @State private var copiedPNG = false
    @State private var isExporting = false
    @State private var shareItem: LCAgentPNGShareItem? = nil
    @State private var activeShareURL: URL? = nil

    init(
        badge: String,
        badgeIcon: String? = nil,
        badgeTint: Color = .accentColor,
        title: String? = nil,
        subtitle: String? = nil,
        rawLanguage: String,
        rawSource: String,
        isClosed: Bool,
        exportFilename: String,
        initialDisplayMode: LCAgentRichDisplayMode = .preview,
        syncImageProvider: (() -> UIImage?)? = nil,
        asyncImageProvider: (@MainActor () async -> UIImage?)? = nil,
        @ViewBuilder extraControls: @escaping () -> ExtraControls,
        @ViewBuilder previewContent: @escaping () -> PreviewContent
    ) {
        self.badge = badge
        self.badgeIcon = badgeIcon
        self.badgeTint = badgeTint
        self.title = title
        self.subtitle = subtitle
        self.rawLanguage = rawLanguage
        self.rawSource = rawSource
        self.isClosed = isClosed
        self.exportFilename = exportFilename
        self.syncImageProvider = syncImageProvider
        self.asyncImageProvider = asyncImageProvider
        self.extraControls = extraControls
        self.previewContent = previewContent
        _displayMode = State(initialValue: initialDisplayMode)
    }

    private var supportsPNGExport: Bool {
        syncImageProvider != nil || asyncImageProvider != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar

            switch displayMode {
            case .preview:
                previewContent()
            case .code:
                LCAgentCodeBlockView(
                    language: rawLanguage,
                    code: rawSource,
                    isClosed: isClosed
                )
            }
        }
        .padding(14)
        .lcRichCardSurface()
        .sheet(item: $shareItem, onDismiss: {
            LCAgentPNGExportHelper.removeTempFile(at: activeShareURL)
            activeShareURL = nil
        }) { item in
            ActivityViewController(activityItems: [item.url])
                .presentationDetents([.medium, .large])
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            copiedPNG = false
        }
    }

    private var headerBar: some View {
        let resolvedTitle = LCAgentDisplayHelpers.nonEmpty(title)
        let resolvedSubtitle = LCAgentDisplayHelpers.nonEmpty(subtitle)

        return VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 6) {
                    badgeGroup
                    Spacer(minLength: 4)
                    modePicker
                    trailingActionButtons
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 6) {
                        badgeGroup
                        Spacer(minLength: 4)
                        modePicker
                    }
                    HStack(alignment: .center, spacing: 2) {
                        Spacer(minLength: 0)
                        trailingActionButtons
                    }
                }
            }

            if resolvedTitle != nil || resolvedSubtitle != nil {
                VStack(alignment: .leading, spacing: 2) {
                    if let resolvedTitle {
                        Text(resolvedTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                    }
                    if let resolvedSubtitle {
                        Text(resolvedSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
        }
    }

    private var badgeGroup: some View {
        HStack(spacing: 6) {
            LCStatusPill(text: badge, systemImage: badgeIcon, tint: badgeTint)
            if !isClosed {
                ProgressView()
                    .controlSize(.mini)
            }
        }
    }

    private var modePicker: some View {
        Picker("Display Mode", selection: $displayMode) {
            ForEach(LCAgentRichDisplayMode.allCases) { mode in
                Text(mode.label).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.mini)
        .fixedSize()
        .accessibilityLabel("Switch between Preview and Code")
    }

    private var trailingActionButtons: some View {
        HStack(spacing: 2) {
            extraControls()

            if supportsPNGExport {
                LCAgentRichIconButton(
                    systemImage: copiedPNG ? "checkmark" : "doc.on.doc",
                    accessibilityLabel: copiedPNG ? "PNG copied" : "Copy as 3x PNG",
                    tint: copiedPNG ? .green : .secondary,
                    isDisabled: isExporting
                ) {
                    performCopyPNG()
                }
                .sensoryFeedback(.success, trigger: copyTick)

                LCAgentRichIconButton(
                    systemImage: "square.and.arrow.up",
                    accessibilityLabel: "Share as 3x PNG",
                    isDisabled: isExporting
                ) {
                    performSharePNG()
                }
            }
        }
    }

    private func performCopyPNG() {
        guard !isExporting else { return }
        if let syncImageProvider {
            if let image = syncImageProvider(),
               LCAgentPNGExportHelper.copyPNGImage(image) {
                copiedPNG = true
                copyTick += 1
            }
            return
        }
        guard let asyncImageProvider else { return }
        isExporting = true
        Task {
            defer { isExporting = false }
            if let image = await asyncImageProvider(),
               LCAgentPNGExportHelper.copyPNGImage(image) {
                copiedPNG = true
                copyTick += 1
            }
        }
    }

    private func performSharePNG() {
        guard !isExporting else { return }
        if let syncImageProvider {
            if let image = syncImageProvider(),
               let url = LCAgentPNGExportHelper.writeTempPNGImage(image, filename: exportFilename) {
                activeShareURL = url
                shareItem = LCAgentPNGShareItem(url: url)
            }
            return
        }
        guard let asyncImageProvider else { return }
        isExporting = true
        Task {
            defer { isExporting = false }
            if let image = await asyncImageProvider(),
               let url = LCAgentPNGExportHelper.writeTempPNGImage(image, filename: exportFilename) {
                activeShareURL = url
                shareItem = LCAgentPNGShareItem(url: url)
            }
        }
    }
}

extension LCAgentRichBlockCard where ExtraControls == EmptyView {
    init(
        badge: String,
        badgeIcon: String? = nil,
        badgeTint: Color = .accentColor,
        title: String? = nil,
        subtitle: String? = nil,
        rawLanguage: String,
        rawSource: String,
        isClosed: Bool,
        exportFilename: String,
        initialDisplayMode: LCAgentRichDisplayMode = .preview,
        syncImageProvider: (() -> UIImage?)? = nil,
        asyncImageProvider: (@MainActor () async -> UIImage?)? = nil,
        @ViewBuilder previewContent: @escaping () -> PreviewContent
    ) {
        self.init(
            badge: badge,
            badgeIcon: badgeIcon,
            badgeTint: badgeTint,
            title: title,
            subtitle: subtitle,
            rawLanguage: rawLanguage,
            rawSource: rawSource,
            isClosed: isClosed,
            exportFilename: exportFilename,
            initialDisplayMode: initialDisplayMode,
            syncImageProvider: syncImageProvider,
            asyncImageProvider: asyncImageProvider,
            extraControls: { EmptyView() },
            previewContent: previewContent
        )
    }
}
