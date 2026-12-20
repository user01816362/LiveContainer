//
//  LCAgentGenerativeUIComponents.swift
//  LiveContainerSwiftUI
//
//  Native SwiftUI component stack and wrapping badge flow layout for rendering
//  parsed LCAgentGenerativeUISpec blocks.
//

import SwiftUI
import UIKit

// MARK: - Components Renderer

struct LCAgentGenerativeUIComponentsStack: View {
    let components: [LCAgentGenerativeUISpec.Component]
    let toggledStepStates: [String: LCAgentGenerativeUISpec.StepStatus]
    let isInteractive: Bool
    let useSingleColumnStats: Bool
    let onToggleStep: (LCAgentGenerativeUISpec.StepItem) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(components) { component in
                renderComponent(component)
            }
        }
    }

    @ViewBuilder
    private func renderComponent(_ component: LCAgentGenerativeUISpec.Component) -> some View {
        switch component.kind {
        case .stats(let title, let items):
            statsGrid(title: title, items: items)
        case .progress(let title, let items):
            progressSection(title: title, items: items)
        case .checklist(let title, let items):
            checklistSection(title: title, items: items)
        case .keyValue(let title, let rows):
            keyValueSection(title: title, rows: rows)
        case .table(let title, let headers, let rows):
            tableSection(title: title, headers: headers, rows: rows)
        case .callout(let style, let title, let message):
            calloutBanner(style: style, title: title, message: message)
        case .timeline(let title, let events):
            timelineSection(title: title, events: events)
        case .badges(let title, let items):
            badgesSection(title: title, items: items)
        case .divider(let label):
            dividerRow(label: label)
        case .text(let content, let isMarkdown, let style):
            textBlock(content: content, isMarkdown: isMarkdown, style: style)
        }
    }

    // MARK: 1. Stats / KPI Grid

    private func statsGrid(title: String?, items: [LCAgentGenerativeUISpec.StatItem]) -> some View {
        let columnCount = (useSingleColumnStats || items.count == 1) ? 1 : 2
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: columnCount)

        return VStack(alignment: .leading, spacing: 6) {
            if let title {
                sectionHeading(title)
            }

            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(items) { item in
                    let accent = LCAgentRichColorPalette.resolveColor(item.color, fallback: .accentColor)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            if let icon = item.icon, UIImage(systemName: icon) != nil {
                                Image(systemName: icon)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(accent)
                                    .accessibilityHidden(true)
                            }
                            Text(item.label)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }

                        Text(item.value)
                            .font(.headline.monospacedDigit().weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)

                        if let delta = item.delta {
                            let trendColor: Color = switch item.trend {
                            case .up: .green
                            case .down: .red
                            case .neutral: .secondary
                            }
                            let trendIcon: String? = switch item.trend {
                            case .up: "arrow.up.right"
                            case .down: "arrow.down.right"
                            case .neutral: nil
                            }
                            HStack(spacing: 3) {
                                if let trendIcon {
                                    Image(systemName: trendIcon)
                                        .font(.system(size: 9, weight: .bold))
                                }
                                Text(delta)
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(LCAgentDisplayHelpers.adaptiveBadgeForeground(for: trendColor, colorScheme: colorScheme))
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color(uiColor: .secondarySystemGroupedBackground))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(accent.opacity(item.color != nil ? 0.22 : 0.08), lineWidth: 0.75)
                    }
                }
            }
        }
    }

    // MARK: 2. Progress Rings & Bars

    private func progressSection(title: String?, items: [LCAgentGenerativeUISpec.ProgressItem]) -> some View {
        let rings = items.filter(\.isRing)
        let bars = items.filter { !$0.isRing }

        return VStack(alignment: .leading, spacing: 8) {
            if let title {
                sectionHeading(title)
            }

            if !rings.isEmpty {
                let ringColumns = Array(repeating: GridItem(.flexible(), spacing: 10), count: min(3, max(1, rings.count)))
                LazyVGrid(columns: ringColumns, spacing: 10) {
                    ForEach(rings) { item in
                        let tint = LCAgentRichColorPalette.resolveColor(item.color, fallback: .accentColor)
                        VStack(spacing: 6) {
                            ZStack {
                                Circle()
                                    .stroke(tint.opacity(0.16), lineWidth: 7)
                                Circle()
                                    .trim(from: 0, to: item.fraction)
                                    .stroke(
                                        AngularGradient(
                                            colors: [tint.opacity(0.75), tint],
                                            center: .center
                                        ),
                                        style: StrokeStyle(lineWidth: 7, lineCap: .round)
                                    )
                                    .rotationEffect(.degrees(-90))

                                Text(item.percentText)
                                    .font(.caption.monospacedDigit().weight(.bold))
                                    .foregroundStyle(.primary)
                            }
                            .frame(width: 58, height: 58)

                            Text(item.label)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)

                            if let detail = item.detail {
                                Text(detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity)
                        .background {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color(uiColor: .secondarySystemGroupedBackground))
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
                        }
                    }
                }
            }

            if !bars.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(bars) { item in
                        let tint = LCAgentRichColorPalette.resolveColor(item.color, fallback: .accentColor)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(item.label)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                Text(item.detail ?? item.percentText)
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }

                            GeometryReader { proxy in
                                let safeFraction = item.fraction.isFinite ? max(0, min(1, item.fraction)) : 0
                                let rawWidth = proxy.size.width * safeFraction
                                let fillWidth = (proxy.size.width.isFinite && rawWidth.isFinite) ? max(4, rawWidth) : 0
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(tint.opacity(0.16))
                                    Capsule()
                                        .fill(
                                            LinearGradient(
                                                colors: [tint.opacity(0.82), tint],
                                                startPoint: .leading,
                                                endPoint: .trailing
                                            )
                                        )
                                        .frame(width: safeFraction > 0 ? fillWidth : 0)
                                }
                            }
                            .frame(height: 8)
                        }
                        .padding(10)
                        .background {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color(uiColor: .secondarySystemGroupedBackground))
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
                        }
                    }
                }
            }
        }
    }

    // MARK: 3. Checklist / Steps

    private func checklistSection(title: String?, items: [LCAgentGenerativeUISpec.StepItem]) -> some View {
        let doneCount = items.filter { (toggledStepStates[$0.id] ?? $0.status) == .done }.count

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let title {
                    sectionHeading(title)
                }
                Spacer(minLength: 4)
                Text("\(doneCount)/\(items.count)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(items) { item in
                    let effectiveStatus = toggledStepStates[item.id] ?? item.status
                    let rowBody = HStack(alignment: .top, spacing: 10) {
                        stepStatusIcon(effectiveStatus)
                            .padding(.top, 1)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(effectiveStatus == .done ? .secondary : .primary)
                                .strikethrough(effectiveStatus == .done, color: .secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            if let detail = item.detail {
                                Text(detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(uiColor: .secondarySystemGroupedBackground))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
                    }

                    if isInteractive && (effectiveStatus == .done || effectiveStatus == .pending) {
                        Button {
                            onToggleStep(item)
                        } label: {
                            rowBody
                        }
                        .buttonStyle(.plain)
                    } else {
                        rowBody
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func stepStatusIcon(_ status: LCAgentGenerativeUISpec.StepStatus) -> some View {
        switch status {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(.green)
        case .inProgress:
            Image(systemName: "circle.dotted.circle.fill")
                .font(.subheadline)
                .foregroundStyle(.blue)
        case .pending:
            Image(systemName: "circle")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(.red)
        case .warning:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.subheadline)
                .foregroundStyle(.orange)
        }
    }

    // MARK: 4. Key-Value Inspector

    private func keyValueSection(title: String?, rows: [LCAgentGenerativeUISpec.KeyValueRow]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                sectionHeading(title)
            }

            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                    if idx > 0 {
                        Divider()
                            .padding(.leading, 10)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(row.key)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 72, alignment: .leading)

                        Spacer(minLength: 6)

                        Text(row.value)
                            .font(row.monospaced ? .caption.monospaced().weight(.medium) : .caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.trailing)

                        if let badge = row.badge {
                            LCAgentBadgePill(badge, tint: .accentColor)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
            }
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
            }
        }
    }

    // MARK: 5. Comparison Table

    private func tableSection(
        title: String?,
        headers: [String],
        rows: [LCAgentGenerativeUISpec.TableRow]
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                sectionHeading(title)
            }

            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    if !headers.isEmpty {
                        GridRow {
                            ForEach(Array(headers.enumerated()), id: \.offset) { colIdx, header in
                                Text(header)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .frame(minWidth: 72, maxWidth: .infinity, alignment: colIdx == 0 ? .leading : .trailing)
                            }
                        }
                        .background(Color.primary.opacity(colorScheme == .light ? 0.05 : 0.09))
                    }

                    ForEach(Array(rows.enumerated()), id: \.element.id) { rowIdx, row in
                        Divider()
                            .gridCellUnsizedAxes(.horizontal)
                        GridRow {
                            ForEach(Array(row.cells.enumerated()), id: \.offset) { colIdx, cell in
                                tableCellContent(cell, isFirstCol: colIdx == 0, isHighlightedRow: row.highlight)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .frame(minWidth: 72, maxWidth: .infinity, alignment: colIdx == 0 ? .leading : .trailing)
                            }
                        }
                        .background {
                            if row.highlight {
                                Color.accentColor.opacity(colorScheme == .light ? 0.10 : 0.16)
                            } else if rowIdx % 2 == 1 {
                                Color.primary.opacity(0.025)
                            } else {
                                Color.clear
                            }
                        }
                    }
                }
            }
            .scrollIndicators(.visible)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            }
        }
    }

    @ViewBuilder
    private func tableCellContent(_ raw: String, isFirstCol: Bool, isHighlightedRow: Bool) -> some View {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !isFirstCol, ["pass", "passed", "yes", "ok", "active", "ready", "supported", "✓"].contains(lower) {
            LCAgentBadgePill(raw, tint: .green)
        } else if !isFirstCol, ["fail", "failed", "no", "error", "blocked", "unsupported", "✗"].contains(lower) {
            LCAgentBadgePill(raw, tint: .red)
        } else if !isFirstCol, ["warn", "warning", "partial", "beta", "pending"].contains(lower) {
            LCAgentBadgePill(raw, tint: .orange)
        } else {
            Text(raw)
                .font(isFirstCol || isHighlightedRow ? .caption.weight(.semibold) : .caption)
                .foregroundStyle(.primary)
                .lineLimit(2)
        }
    }

    // MARK: 6. Callout / Alert

    private func calloutBanner(
        style: LCAgentGenerativeUISpec.CalloutStyle,
        title: String?,
        message: String
    ) -> some View {
        let fg = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: style.tint, colorScheme: colorScheme)

        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: style.icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(fg)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                if let title {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(fg)
                }
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(11)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(style.tint.opacity(colorScheme == .light ? 0.10 : 0.16))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(style.tint.opacity(0.28), lineWidth: 0.75)
        }
    }

    // MARK: 7. Timeline

    private func timelineSection(title: String?, events: [LCAgentGenerativeUISpec.TimelineEvent]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                sectionHeading(title)
            }

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(events.enumerated()), id: \.element.id) { idx, event in
                    let isLast = idx == events.count - 1
                    let dotColor: Color = switch event.status {
                    case .done: .green
                    case .inProgress: .blue
                    case .failed: .red
                    case .warning: .orange
                    case .pending: .secondary
                    }

                    HStack(alignment: .top, spacing: 10) {
                        VStack(spacing: 0) {
                            Circle()
                                .fill(dotColor)
                                .frame(width: 9, height: 9)
                                .padding(.top, 4)

                            if !isLast {
                                Rectangle()
                                    .fill(Color.primary.opacity(0.14))
                                    .frame(width: 1.5)
                                    .frame(maxHeight: .infinity)
                                    .padding(.top, 3)
                            }
                        }
                        .frame(width: 12)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(event.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 4)
                                if let time = event.time {
                                    Text(time)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let detail = event.detail {
                                Text(detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.bottom, isLast ? 2 : 12)
                    }
                }
            }
            .padding(10)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
            }
        }
    }

    // MARK: 8. Badges Flow

    private func badgesSection(title: String?, items: [LCAgentGenerativeUISpec.BadgeItem]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                sectionHeading(title)
            }

            LCAgentBadgeFlowLayout(spacing: 6) {
                ForEach(items) { item in
                    let tint = LCAgentRichColorPalette.resolveColor(item.color, fallback: .secondary)
                    let validIcon = item.icon.flatMap { UIImage(systemName: $0) != nil ? $0 : nil }
                    LCAgentBadgePill(item.label, systemImage: validIcon, tint: tint)
                }
            }
        }
    }

    // MARK: 9. Divider & Text / Markdown

    private func dividerRow(label: String?) -> some View {
        Group {
            if let label {
                HStack(spacing: 8) {
                    VStack { Divider() }
                    Text(label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    VStack { Divider() }
                }
            } else {
                Divider()
            }
        }
        .padding(.vertical, 2)
    }

    private func textBlock(content: String, isMarkdown: Bool, style: String?) -> some View {
        let font: Font = switch (style ?? "").lowercased() {
        case "title": .subheadline.weight(.bold)
        case "headline", "heading": .subheadline.weight(.semibold)
        case "caption", "footnote": .caption
        default: .callout
        }

        return Group {
            if isMarkdown, let attributed = LCAgentMarkdownRenderCache.inlineAttributedString(content) {
                Text(attributed)
            } else {
                Text(content)
            }
        }
        .font(font)
        .foregroundStyle((style ?? "").lowercased() == "caption" ? .secondary : .primary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

// MARK: - Wrapping Flow Layout for Badges

private struct LCAgentBadgeFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxUsedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += lineHeight + spacing
                lineHeight = 0
            }
            maxUsedWidth = max(maxUsedWidth, currentX + size.width)
            currentX += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: maxUsedWidth, height: currentY + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += lineHeight + spacing
                lineHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            currentX += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
