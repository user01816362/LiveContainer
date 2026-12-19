//
//  LCAgentChartBlockView.swift
//  LiveContainerSwiftUI
//
//  Native Apple Swift Charts renderer for AI ```chart / ```charts fenced JSON
//  blocks with tolerant schema decoding, interactive legend inspection,
//  Liquid Glass card chrome, and @3x PNG copy/share export.
//

import Charts
import SwiftUI

// MARK: - Chart Spec Model & Tolerant Parser

nonisolated struct LCAgentChartSpec: Equatable, Sendable {
    enum ChartType: String, Equatable, Sendable {
        case bar
        case horizontalBar = "horizontal_bar"
        case line
        case area
        case sparkline
        case donut
        case pie

        var badgeLabel: String {
            switch self {
            case .bar: return "BAR"
            case .horizontalBar: return "H-BAR"
            case .line: return "LINE"
            case .area: return "AREA"
            case .sparkline: return "SPARKLINE"
            case .donut: return "DONUT"
            case .pie: return "PIE"
            }
        }

        var systemImage: String {
            switch self {
            case .bar: return "chart.bar.fill"
            case .horizontalBar: return "chart.bar.xaxis"
            case .line: return "chart.xyaxis.line"
            case .area: return "chart.line.uptrend.xyaxis"
            case .sparkline: return "waveform.path.ecg"
            case .donut, .pie: return "chart.pie.fill"
            }
        }

        nonisolated static func parse(_ raw: String?) -> ChartType {
            let normalized = (raw ?? "bar")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "-", with: "_")
                .replacingOccurrences(of: " ", with: "_")

            switch normalized {
            case "bar", "bars", "column", "columns", "vertical_bar":
                return .bar
            case "horizontal_bar", "hbar", "bar_horizontal", "horizontal":
                return .horizontalBar
            case "line", "lines":
                return .line
            case "area", "filled_line":
                return .area
            case "sparkline", "spark", "mini_line":
                return .sparkline
            case "donut", "doughnut", "ring":
                return .donut
            case "pie":
                return .pie
            default:
                return .bar
            }
        }
    }

    struct Datum: Identifiable, Equatable, Sendable {
        let id: String
        let index: Int
        let label: String
        let value: Double
        let seriesName: String
        let colorToken: String?
    }

    struct SeriesInfo: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let colorToken: String?
        let index: Int
    }

    let type: ChartType
    let title: String?
    let subtitle: String?
    let xLabel: String?
    let yLabel: String?
    let unit: String?
    let showLegend: Bool
    let showValues: Bool
    let points: [Datum]
    let seriesList: [SeriesInfo]
    let isMultiSeries: Bool

    static let maxRawJSONUTF8Bytes = 200_000
    static let maxPoints = 250
    static let maxSeries = 16
    static let maxNumberMagnitude = 1e15

    var totalValue: Double {
        points.reduce(0) { acc, datum in
            guard datum.value.isFinite, datum.value > 0 else { return acc }
            let next = acc + datum.value
            return next.isFinite ? next : acc
        }
    }

    nonisolated static func safeInt(_ value: Double) -> Int? {
        guard value.isFinite, value >= Double(Int.min), value < Double(Int.max) else {
            return nil
        }
        return Int(value)
    }

    private nonisolated static func validatedNumber(_ d: Double) -> Double? {
        guard d.isFinite, abs(d) <= maxNumberMagnitude else { return nil }
        return d
    }

    nonisolated static func parse(from rawJSON: String) -> LCAgentChartSpec? {
        guard rawJSON.utf8.count <= maxRawJSONUTF8Bytes else { return nil }
        let trimmed = rawJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
              let data = trimmed.data(using: .utf8),
              let rootValue = try? JSONDecoder().decode(LCJSONValue.self, from: data),
              case .object(let root) = rootValue else {
            return nil
        }

        let chartType = ChartType.parse(stringValue(root["type"] ?? root["chartType"] ?? root["chart_type"]))
        let title = nonEmptyString(root["title"])
        let subtitle = nonEmptyString(root["subtitle"] ?? root["description"])
        let xLabel = nonEmptyString(root["xLabel"] ?? root["x_label"])
        let yLabel = nonEmptyString(root["yLabel"] ?? root["y_label"])
        let unit = nonEmptyString(root["unit"] ?? root["suffix"])
        let explicitLegend = boolValue(root["showLegend"] ?? root["show_legend"])
        let showValues = boolValue(root["showValues"] ?? root["show_values"]) ?? false

        var points: [Datum] = []
        var seriesList: [SeriesInfo] = []
        var isMultiSeries = false

        if case .array(let rawSeries) = root["series"], !rawSeries.isEmpty {
            let cappedSeries = rawSeries.prefix(maxSeries)
            isMultiSeries = cappedSeries.count > 1
            for (sIdx, item) in cappedSeries.enumerated() {
                guard points.count < maxPoints else { break }
                guard case .object(let sObj) = item else { continue }
                let name = nonEmptyString(sObj["name"] ?? sObj["label"] ?? sObj["title"]) ?? "Series \(sIdx + 1)"
                let seriesColor = nonEmptyString(sObj["color"])
                let rawPointsValue = sObj["points"] ?? sObj["data"] ?? sObj["values"]
                guard case .array(let rawPoints) = rawPointsValue else { continue }

                var addedForSeries = 0
                for (pIdx, pVal) in rawPoints.enumerated() {
                    guard points.count < maxPoints else { break }
                    if let parsedPoint = parseSeriesPoint(pVal, index: pIdx, seriesName: name, seriesIndex: sIdx, fallbackColor: seriesColor) {
                        points.append(parsedPoint)
                        addedForSeries += 1
                    }
                }
                if addedForSeries > 0 {
                    seriesList.append(SeriesInfo(id: "\(sIdx)-\(name)", name: name, colorToken: seriesColor, index: sIdx))
                }
            }
            isMultiSeries = seriesList.count > 1
        }

        if points.isEmpty, case .array(let rawData) = root["data"] ?? root["values"] ?? root["points"] {
            var seenGroups: [String: Int] = [:]
            var groupColors: [String: String] = [:]
            var hasExplicitGroups = false

            for (idx, item) in rawData.enumerated() {
                guard points.count < maxPoints else { break }
                if let parsed = parseSingleDatum(item, index: idx) {
                    let groupName = parsed.datum.seriesName
                    if seenGroups[groupName] == nil {
                        guard seenGroups.count < maxSeries else { continue }
                        seenGroups[groupName] = seenGroups.count
                        if let color = parsed.datum.colorToken {
                            groupColors[groupName] = color
                        }
                    }
                    points.append(parsed.datum)
                    if parsed.hasGroup {
                        hasExplicitGroups = true
                    }
                }
            }

            if hasExplicitGroups && seenGroups.count > 1 {
                isMultiSeries = true
                seriesList = seenGroups
                    .sorted { $0.value < $1.value }
                    .map { SeriesInfo(id: "\($0.value)-\($0.key)", name: $0.key, colorToken: groupColors[$0.key], index: $0.value) }
            }
        }

        guard !points.isEmpty else { return nil }

        let defaultLegend = isMultiSeries || chartType == .donut || chartType == .pie
        let showLegend = explicitLegend ?? defaultLegend

        return LCAgentChartSpec(
            type: chartType,
            title: title,
            subtitle: subtitle,
            xLabel: xLabel,
            yLabel: yLabel,
            unit: unit,
            showLegend: showLegend,
            showValues: showValues,
            points: points,
            seriesList: seriesList,
            isMultiSeries: isMultiSeries
        )
    }

    private nonisolated static func parseSingleDatum(_ value: LCJSONValue, index: Int) -> (datum: Datum, hasGroup: Bool)? {
        switch value {
        case .object(let obj):
            guard let numeric = doubleValue(obj["value"] ?? obj["y"] ?? obj["count"] ?? obj["amount"]) else {
                return nil
            }
            let label = stringValue(obj["label"] ?? obj["x"] ?? obj["name"] ?? obj["category"] ?? obj["date"]) ?? "#\(index + 1)"
            let group = nonEmptyString(obj["group"] ?? obj["series"])
            let color = nonEmptyString(obj["color"])
            let seriesName = group ?? "Value"
            let datum = Datum(
                id: "d-\(index)-\(seriesName)-\(label)",
                index: index,
                label: label,
                value: numeric,
                seriesName: seriesName,
                colorToken: color
            )
            return (datum, group != nil)
        case .int(let n):
            guard let numeric = validatedNumber(Double(n)) else { return nil }
            return (Datum(id: "d-\(index)", index: index, label: "\(index + 1)", value: numeric, seriesName: "Value", colorToken: nil), false)
        case .double(let d):
            guard let numeric = validatedNumber(d) else { return nil }
            return (Datum(id: "d-\(index)", index: index, label: "\(index + 1)", value: numeric, seriesName: "Value", colorToken: nil), false)
        default:
            return nil
        }
    }

    private nonisolated static func parseSeriesPoint(
        _ value: LCJSONValue,
        index: Int,
        seriesName: String,
        seriesIndex: Int,
        fallbackColor: String?
    ) -> Datum? {
        switch value {
        case .object(let obj):
            guard let y = doubleValue(obj["y"] ?? obj["value"] ?? obj["count"]) else {
                return nil
            }
            let x = stringValue(obj["x"] ?? obj["label"] ?? obj["name"] ?? obj["date"]) ?? "\(index + 1)"
            let color = nonEmptyString(obj["color"]) ?? fallbackColor
            return Datum(
                id: "s\(seriesIndex)-p\(index)-\(x)",
                index: index,
                label: x,
                value: y,
                seriesName: seriesName,
                colorToken: color
            )
        case .array(let pair) where pair.count >= 2:
            guard let y = doubleValue(pair[1]) else { return nil }
            let x = stringValue(pair[0]) ?? "\(index + 1)"
            return Datum(
                id: "s\(seriesIndex)-p\(index)-\(x)",
                index: index,
                label: x,
                value: y,
                seriesName: seriesName,
                colorToken: fallbackColor
            )
        case .int(let n):
            guard let numeric = validatedNumber(Double(n)) else { return nil }
            return Datum(id: "s\(seriesIndex)-p\(index)", index: index, label: "\(index + 1)", value: numeric, seriesName: seriesName, colorToken: fallbackColor)
        case .double(let d):
            guard let numeric = validatedNumber(d) else { return nil }
            return Datum(id: "s\(seriesIndex)-p\(index)", index: index, label: "\(index + 1)", value: numeric, seriesName: seriesName, colorToken: fallbackColor)
        default:
            return nil
        }
    }

    private nonisolated static func stringValue(_ value: LCJSONValue?) -> String? {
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

    private nonisolated static func nonEmptyString(_ value: LCJSONValue?) -> String? {
        guard let str = stringValue(value) else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private nonisolated static func doubleValue(_ value: LCJSONValue?) -> Double? {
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

    private nonisolated static func boolValue(_ value: LCJSONValue?) -> Bool? {
        guard let value else { return nil }
        switch value {
        case .bool(let b): return b
        case .string(let s):
            switch s.lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        case .int(let i): return i != 0
        default: return nil
        }
    }

    func formattedValue(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        let numberText: String
        let absVal = abs(value)
        if absVal >= 1_000_000 {
            numberText = String(format: "%.1fM", value / 1_000_000)
        } else if absVal >= 10_000 {
            numberText = String(format: "%.1fk", value / 1_000)
        } else if value.rounded() == value, let intVal = Self.safeInt(value) {
            numberText = intVal.formatted()
        } else if absVal < 10 {
            numberText = String(format: "%.2f", value)
        } else {
            numberText = String(format: "%.1f", value)
        }
        guard let unit, !unit.isEmpty else { return numberText }
        if unit == "%" || unit == "°" {
            return "\(numberText)\(unit)"
        }
        if unit == "$" || unit == "€" || unit == "£" {
            return "\(unit)\(numberText)"
        }
        return "\(numberText) \(unit)"
    }
}

// MARK: - Chart Block View

struct LCAgentChartBlockView: View {
    let rawJSON: String
    let isClosed: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var showRawJSON = false
    @State private var selectedDatumID: String? = nil
    @State private var selectedSeriesName: String? = nil
    @State private var copyTick = 0
    @State private var copiedPNG = false
    @State private var shareItem: LCAgentPNGShareItem? = nil

    var body: some View {
        let parsed = LCAgentChartSpec.parse(from: rawJSON)

        if let spec = parsed {
            if showRawJSON {
                VStack(alignment: .leading, spacing: 6) {
                    chartHeaderBar(spec: spec)
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
                    LCAgentCodeBlockView(language: "json", code: rawJSON, isClosed: isClosed)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 8)
                }
                .background {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(.tertiarySystemGroupedBackground))
                }
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                }
            } else {
                chartCard(spec: spec)
            }
        } else if !isClosed {
            LCAgentRichStreamingCard(
                badge: "CHART",
                systemImage: "chart.bar.xaxis",
                statusText: "Streaming chart data…"
            )
        } else {
            LCAgentCodeBlockView(language: "chart", code: rawJSON, isClosed: isClosed)
        }
    }

    private func chartCard(spec: LCAgentChartSpec) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            chartHeaderBar(spec: spec)

            if let summary = activeSelectionSummary(for: spec) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(summary.color)
                        .frame(width: 8, height: 8)
                    Text(summary.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(summary.valueText)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.secondary)
                    Button {
                        selectedDatumID = nil
                        selectedSeriesName = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear chart selection")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                }
            }

            LCAgentChartCanvasBody(
                spec: spec,
                selectedDatumID: selectedDatumID,
                selectedSeriesName: selectedSeriesName
            )

            if spec.showLegend {
                interactiveLegend(for: spec)
            }
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.tertiarySystemGroupedBackground))
        }
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
        }
        .sheet(item: $shareItem) { item in
            ActivityViewController(activityItems: [item.url])
                .presentationDetents([.medium, .large])
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            copiedPNG = false
        }
    }

    private func chartHeaderBar(spec: LCAgentChartSpec) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    LCAgentBadgePill(spec.type.badgeLabel, systemImage: spec.type.systemImage, tint: .blue)
                    if !isClosed {
                        ProgressView()
                            .controlSize(.mini)
                    }
                }

                if let title = spec.title {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                }
                if let subtitle = spec.subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 6)

            HStack(spacing: 2) {
                LCAgentRichIconButton(
                    systemImage: copiedPNG ? "checkmark" : "photo.on.rectangle",
                    accessibilityLabel: copiedPNG ? "Chart PNG copied" : "Copy chart as 3x PNG",
                    tint: copiedPNG ? .green : .secondary
                ) {
                    let exportView = makeExportSnapshot(spec: spec)
                    if LCAgentPNGExportHelper.copyPNG(exportView, width: 390, colorScheme: colorScheme) {
                        copiedPNG = true
                        copyTick += 1
                    }
                }
                .sensoryFeedback(.success, trigger: copyTick)

                LCAgentRichIconButton(
                    systemImage: "square.and.arrow.up",
                    accessibilityLabel: "Share chart as 3x PNG"
                ) {
                    let exportView = makeExportSnapshot(spec: spec)
                    let name = spec.title ?? "chart-\(spec.type.rawValue)"
                    if let url = LCAgentPNGExportHelper.writeTempPNG(exportView, filename: name, width: 390, colorScheme: colorScheme) {
                        shareItem = LCAgentPNGShareItem(url: url)
                    }
                }

                LCAgentRichIconButton(
                    systemImage: "chevron.left.forwardslash.chevron.right",
                    accessibilityLabel: showRawJSON ? "Show rendered chart" : "Show raw chart JSON",
                    isActive: showRawJSON
                ) {
                    withAnimation(.snappy(duration: 0.2)) {
                        showRawJSON.toggle()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func interactiveLegend(for spec: LCAgentChartSpec) -> some View {
        if spec.isMultiSeries && !spec.seriesList.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 6) {
                    ForEach(spec.seriesList) { series in
                        let isSelected = selectedSeriesName == series.name
                        let color = LCAgentRichColorPalette.resolveColor(
                            series.colorToken,
                            fallback: LCAgentRichColorPalette.seriesColor(at: series.index)
                        )
                        Button {
                            selectedDatumID = nil
                            selectedSeriesName = isSelected ? nil : series.name
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(color)
                                    .frame(width: 7, height: 7)
                                Text(series.name)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background {
                                Capsule()
                                    .fill(isSelected ? color.opacity(0.20) : Color.primary.opacity(0.05))
                            }
                            .overlay {
                                Capsule()
                                    .strokeBorder(isSelected ? color.opacity(0.6) : Color.clear, lineWidth: 1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 6) {
                    ForEach(spec.points) { point in
                        let isSelected = selectedDatumID == point.id
                        let color = LCAgentRichColorPalette.resolveColor(
                            point.colorToken,
                            fallback: LCAgentRichColorPalette.seriesColor(at: point.index)
                        )
                        Button {
                            selectedSeriesName = nil
                            selectedDatumID = isSelected ? nil : point.id
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(color)
                                    .frame(width: 7, height: 7)
                                Text(point.label)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(spec.formattedValue(point.value))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background {
                                Capsule()
                                    .fill(isSelected ? color.opacity(0.20) : Color.primary.opacity(0.05))
                            }
                            .overlay {
                                Capsule()
                                    .strokeBorder(isSelected ? color.opacity(0.6) : Color.clear, lineWidth: 1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func activeSelectionSummary(for spec: LCAgentChartSpec) -> (title: String, valueText: String, color: Color)? {
        if let selectedDatumID, let datum = spec.points.first(where: { $0.id == selectedDatumID }) {
            let color = LCAgentRichColorPalette.resolveColor(
                datum.colorToken,
                fallback: LCAgentRichColorPalette.seriesColor(at: datum.index)
            )
            let total = spec.totalValue
            let shareText: String
            if total.isFinite && total > 0 && (spec.type == .donut || spec.type == .pie || !spec.isMultiSeries) {
                let rawPct = (max(0, datum.value) / total) * 100.0
                let roundedPct = rawPct.rounded()
                if rawPct.isFinite, roundedPct.isFinite, let pct = LCAgentChartSpec.safeInt(roundedPct) {
                    shareText = "\(spec.formattedValue(datum.value)) (\(pct)%)"
                } else {
                    shareText = spec.formattedValue(datum.value)
                }
            } else {
                shareText = spec.formattedValue(datum.value)
            }
            return (datum.label, shareText, color)
        }

        if let selectedSeriesName,
           let series = spec.seriesList.first(where: { $0.name == selectedSeriesName }) {
            let seriesPoints = spec.points.filter { $0.seriesName == selectedSeriesName && $0.value.isFinite }
            let sum = seriesPoints.reduce(0) { acc, item in
                let next = acc + item.value
                return next.isFinite ? next : acc
            }
            let avg = seriesPoints.isEmpty ? 0 : sum / Double(seriesPoints.count)
            let color = LCAgentRichColorPalette.resolveColor(
                series.colorToken,
                fallback: LCAgentRichColorPalette.seriesColor(at: series.index)
            )
            return (
                series.name,
                "Total \(spec.formattedValue(sum)) · Avg \(spec.formattedValue(avg))",
                color
            )
        }

        return nil
    }

    private func makeExportSnapshot(spec: LCAgentChartSpec) -> some View {
        LCAgentRichExportCard(
            title: spec.title,
            subtitle: spec.subtitle,
            badge: spec.type.badgeLabel,
            badgeIcon: spec.type.systemImage
        ) {
            VStack(alignment: .leading, spacing: 10) {
                LCAgentChartCanvasBody(
                    spec: spec,
                    selectedDatumID: nil,
                    selectedSeriesName: nil
                )
                if spec.showLegend {
                    staticExportLegend(for: spec)
                }
            }
        }
    }

    @ViewBuilder
    private func staticExportLegend(for spec: LCAgentChartSpec) -> some View {
        let entries: [(String, Color, String?)] = spec.isMultiSeries
            ? spec.seriesList.map { s in
                (s.name, LCAgentRichColorPalette.resolveColor(s.colorToken, fallback: LCAgentRichColorPalette.seriesColor(at: s.index)), nil)
            }
            : spec.points.prefix(8).map { p in
                (p.label, LCAgentRichColorPalette.resolveColor(p.colorToken, fallback: LCAgentRichColorPalette.seriesColor(at: p.index)), spec.formattedValue(p.value))
            }

        LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                HStack(spacing: 5) {
                    Circle()
                        .fill(entry.1)
                        .frame(width: 7, height: 7)
                    Text(entry.0)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let val = entry.2 {
                        Text(val)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }
}

// MARK: - Chart Canvas Body (Reusable for Live & @3x PNG Export)

private struct LCAgentChartCanvasBody: View {
    let spec: LCAgentChartSpec
    let selectedDatumID: String?
    let selectedSeriesName: String?

    private var accessibilityDescription: String {
        let heading = spec.title ?? "\(spec.type.badgeLabel.lowercased()) chart"
        let preview = spec.points.prefix(6).map { "\($0.label): \(spec.formattedValue($0.value))" }.joined(separator: ", ")
        return "\(heading). \(spec.points.count) data points. \(preview)"
    }

    var body: some View {
        Group {
            switch spec.type {
            case .bar:
                verticalBarChart
            case .horizontalBar:
                horizontalBarChart
            case .line:
                lineChart
            case .area:
                areaChart
            case .sparkline:
                sparklineChart
            case .donut:
                sectorChart(innerRatio: 0.58)
            case .pie:
                sectorChart(innerRatio: 0.0)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription)
    }

    private func color(for point: LCAgentChartSpec.Datum) -> Color {
        if spec.isMultiSeries,
           let series = spec.seriesList.first(where: { $0.name == point.seriesName }) {
            return LCAgentRichColorPalette.resolveColor(
                point.colorToken ?? series.colorToken,
                fallback: LCAgentRichColorPalette.seriesColor(at: series.index)
            )
        }
        return LCAgentRichColorPalette.resolveColor(
            point.colorToken,
            fallback: LCAgentRichColorPalette.seriesColor(at: point.index)
        )
    }

    private func opacity(for point: LCAgentChartSpec.Datum) -> Double {
        if let selectedDatumID {
            return point.id == selectedDatumID ? 1.0 : 0.35
        }
        if let selectedSeriesName {
            return point.seriesName == selectedSeriesName ? 1.0 : 0.28
        }
        return 1.0
    }

    private var verticalBarChart: some View {
        let base = Chart(spec.points) { point in
            if spec.isMultiSeries {
                BarMark(
                    x: .value(spec.xLabel ?? "Category", point.label),
                    y: .value(spec.yLabel ?? "Value", point.value)
                )
                .cornerRadius(5)
                .position(by: .value("Series", point.seriesName))
                .foregroundStyle(color(for: point))
                .opacity(opacity(for: point))
                .annotation(position: .top, spacing: 3) {
                    if spec.showValues {
                        Text(spec.formattedValue(point.value))
                            .font(.system(size: 9, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                BarMark(
                    x: .value(spec.xLabel ?? "Category", point.label),
                    y: .value(spec.yLabel ?? "Value", point.value)
                )
                .cornerRadius(6)
                .foregroundStyle(color(for: point).gradient)
                .opacity(opacity(for: point))
                .annotation(position: .top, spacing: 3) {
                    if spec.showValues {
                        Text(spec.formattedValue(point.value))
                            .font(.system(size: 9, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .chartLegend(.hidden)
        .frame(height: 210)

        return applyAxisLabels(to: base)
    }

    private var horizontalBarChart: some View {
        let uniqueLabels = Set(spec.points.map(\.label)).count
        let dynamicHeight = min(360, max(165, CGFloat(uniqueLabels) * 34))

        return Chart(spec.points) { point in
            BarMark(
                x: .value(spec.yLabel ?? "Value", point.value),
                y: .value(spec.xLabel ?? "Category", point.label)
            )
            .cornerRadius(5)
            .foregroundStyle(color(for: point).gradient)
            .opacity(opacity(for: point))
            .annotation(position: .trailing, spacing: 4) {
                if spec.showValues || !spec.isMultiSeries {
                    Text(spec.formattedValue(point.value))
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .chartLegend(.hidden)
        .frame(height: dynamicHeight)
    }

    private var lineChart: some View {
        let countsBySeries = Dictionary(grouping: spec.points, by: \.seriesName).mapValues(\.count)
        let base = Chart(spec.points) { point in
            let interpolation: InterpolationMethod = (countsBySeries[point.seriesName] ?? 0) >= 3 ? .catmullRom : .linear
            LineMark(
                x: .value(spec.xLabel ?? "X", point.label),
                y: .value(spec.yLabel ?? "Y", point.value),
                series: .value("Series", point.seriesName)
            )
            .interpolationMethod(interpolation)
            .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            .foregroundStyle(color(for: point))
            .opacity(opacity(for: point))

            PointMark(
                x: .value(spec.xLabel ?? "X", point.label),
                y: .value(spec.yLabel ?? "Y", point.value)
            )
            .symbolSize(selectedDatumID == point.id ? 64 : 28)
            .foregroundStyle(color(for: point))
            .opacity(opacity(for: point))
        }
        .chartLegend(.hidden)
        .frame(height: 205)

        return applyAxisLabels(to: base)
    }

    private var areaChart: some View {
        let countsBySeries = Dictionary(grouping: spec.points, by: \.seriesName).mapValues(\.count)
        let base = Chart(spec.points) { point in
            let lineColor = color(for: point)
            let interpolation: InterpolationMethod = (countsBySeries[point.seriesName] ?? 0) >= 3 ? .catmullRom : .linear
            AreaMark(
                x: .value(spec.xLabel ?? "X", point.label),
                y: .value(spec.yLabel ?? "Y", point.value),
                series: .value("Series", point.seriesName)
            )
            .interpolationMethod(interpolation)
            .foregroundStyle(
                LinearGradient(
                    colors: [lineColor.opacity(0.32), lineColor.opacity(0.03)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .opacity(opacity(for: point))

            LineMark(
                x: .value(spec.xLabel ?? "X", point.label),
                y: .value(spec.yLabel ?? "Y", point.value),
                series: .value("Series", point.seriesName)
            )
            .interpolationMethod(interpolation)
            .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round))
            .foregroundStyle(lineColor)
            .opacity(opacity(for: point))
        }
        .chartLegend(.hidden)
        .frame(height: 205)

        return applyAxisLabels(to: base)
    }

    private var sparklineChart: some View {
        let firstVal = spec.points.first?.value ?? 0
        let lastVal = spec.points.last?.value ?? 0
        let delta = lastVal - firstVal
        let rawPct: Double? = (firstVal.isFinite && lastVal.isFinite && delta.isFinite && firstVal != 0)
            ? (delta / abs(firstVal)) * 100.0
            : nil
        let pctChange: Double? = rawPct.flatMap { $0.isFinite ? $0 : nil }
        let sparkInterpolation: InterpolationMethod = spec.points.count >= 3 ? .catmullRom : .linear
        let accentColor = LCAgentRichColorPalette.resolveColor(
            spec.points.first?.colorToken,
            fallback: delta >= 0 ? .green : .red
        )

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(spec.formattedValue(lastVal))
                    .font(.title3.monospacedDigit().weight(.bold))
                    .foregroundStyle(.primary)

                if let pctChange, pctChange.isFinite {
                    let sign = pctChange >= 0 ? "+" : ""
                    LCAgentBadgePill(
                        String(format: "%@%.1f%%", sign, pctChange),
                        systemImage: pctChange >= 0 ? "arrow.up.right" : "arrow.down.right",
                        tint: pctChange >= 0 ? .green : .red
                    )
                }

                Spacer(minLength: 4)

                if let firstLabel = spec.points.first?.label, let lastLabel = spec.points.last?.label, firstLabel != lastLabel {
                    Text("\(firstLabel) → \(lastLabel)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Chart(spec.points) { point in
                AreaMark(
                    x: .value("Index", point.index),
                    y: .value("Value", point.value)
                )
                .interpolationMethod(sparkInterpolation)
                .foregroundStyle(
                    LinearGradient(
                        colors: [accentColor.opacity(0.28), accentColor.opacity(0.02)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                LineMark(
                    x: .value("Index", point.index),
                    y: .value("Value", point.value)
                )
                .interpolationMethod(sparkInterpolation)
                .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round))
                .foregroundStyle(accentColor)
            }
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .chartLegend(.hidden)
            .frame(height: 86)
        }
    }

    @ViewBuilder
    private func applyAxisLabels<Content: View>(to chart: Content) -> some View {
        switch (spec.xLabel, spec.yLabel) {
        case (let x?, let y?):
            chart
                .chartXAxisLabel(x)
                .chartYAxisLabel(y)
        case (let x?, nil):
            chart
                .chartXAxisLabel(x)
        case (nil, let y?):
            chart
                .chartYAxisLabel(y)
        case (nil, nil):
            chart
        }
    }

    @ViewBuilder
    private func sectorChart(innerRatio: Double) -> some View {
        let positivePoints = spec.points.filter { $0.value.isFinite && $0.value > 0 }
        let totalPositive = positivePoints.reduce(0.0) { acc, pt in
            let next = acc + pt.value
            return next.isFinite ? next : acc
        }

        if positivePoints.isEmpty || !totalPositive.isFinite || totalPositive <= 0 || spec.totalValue <= 0 {
            VStack(spacing: 8) {
                Image(systemName: "chart.pie")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Text("No positive values to display")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 160)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            }
        } else {
            let selectedDatum = positivePoints.first { $0.id == selectedDatumID }

            Chart(positivePoints) { point in
                SectorMark(
                    angle: .value("Value", point.value),
                    innerRadius: innerRatio > 0 ? .ratio(innerRatio) : .ratio(0.0),
                    angularInset: 1.5
                )
                .cornerRadius(4)
                .foregroundStyle(color(for: point))
                .opacity(opacity(for: point))
            }
            .chartLegend(.hidden)
            .chartBackground { _ in
                if innerRatio > 0 {
                    VStack(spacing: 2) {
                        Text(selectedDatum?.label ?? "Total")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(maxWidth: 96)
                        Text(spec.formattedValue(selectedDatum?.value ?? totalPositive))
                            .font(.subheadline.monospacedDigit().weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(height: 215)
        }
    }
}
