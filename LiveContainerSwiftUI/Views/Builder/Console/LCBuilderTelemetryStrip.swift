//
//  LCBuilderTelemetryStrip.swift
//  LiveContainerSwiftUI
//
//  Appwright-inspired build telemetry strip for the Builder Console tab:
//  Last Build duration/phase, live phys_footprint & memory delta (amber when
//  > 10 MB), compile parallelism + incremental cache hits, and collapsible
//  per-phase timing bars.
//

import SwiftUI

struct LCBuilderTelemetryStrip: View {
    let buildResult: LCStudioBuildResult?
    let isBuilding: Bool
    let buildStatus: String

    private let prefs = LCBuilderGlobalPreferences.shared

    @State private var isPhaseTimingsExpanded = false

    private var footprintMB: Double {
        Double(LCBuilderGlobalPreferences.currentFootprintBytes()) / 1_048_576.0
    }

    private var memoryDeltaBytes: Int64? {
        guard let result = buildResult,
              result.memoryBeforeBytes > 0 || result.memoryAfterBytes > 0 else {
            return nil
        }
        return Int64(clamping: result.memoryAfterBytes) - Int64(clamping: result.memoryBeforeBytes)
    }

    private var memoryDeltaMB: Double? {
        memoryDeltaBytes.map { Double($0) / 1_048_576.0 }
    }

    private var isHighMemoryDelta: Bool {
        guard let delta = memoryDeltaBytes else { return false }
        return delta > 10 * 1024 * 1024
    }

    private var sortedPhaseTimings: [LCStudioPhaseTiming] {
        guard let timings = buildResult?.phaseTimings, !timings.isEmpty else {
            return []
        }
        return timings.sorted { lhs, rhs in
            if lhs.durationSeconds != rhs.durationSeconds {
                return lhs.durationSeconds > rhs.durationSeconds
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                lastBuildTile
                memoryTile
                jobsAndCacheTile
            }

            if !sortedPhaseTimings.isEmpty {
                phaseTimingsDisclosure
            }
        }
    }

    // MARK: - Stat Tiles

    private var lastBuildTile: some View {
        let value: String
        let subtitle: String
        let tint: Color

        if isBuilding {
            value = "Active"
            subtitle = buildStatus.isEmpty ? "Building…" : buildStatus
            tint = .accentColor
        } else if let result = buildResult {
            value = Self.formatDuration(result.durationSeconds)
            subtitle = result.succeeded ? "iOS \(result.sdkVersion)" : "\(result.errorCount) err"
            tint = result.succeeded ? .green : .red
        } else {
            value = "—"
            subtitle = "No builds"
            tint = .secondary
        }

        return LCBuilderStatTile(
            title: "Last Build",
            value: value,
            subtitle: subtitle,
            systemImage: isBuilding ? "hammer.fill" : (buildResult?.succeeded == false ? "xmark.octagon.fill" : "clock"),
            tint: tint
        )
    }

    private var memoryTile: some View {
        let deltaText: String
        let tint: Color

        if let deltaMB = memoryDeltaMB {
            let sign = deltaMB >= 0 ? "+" : ""
            deltaText = "Δ \(sign)\(String(format: "%.1f", deltaMB)) MB"
            tint = isHighMemoryDelta ? .orange : .green
        } else {
            deltaText = prefs.memoryCapMB > 0 ? "Cap \(prefs.memoryCapMB) MB" : "Auto cap"
            tint = .blue
        }

        return LCBuilderStatTile(
            title: "Memory",
            value: String(format: "%.0f MB", footprintMB),
            subtitle: deltaText,
            systemImage: "memorychip",
            tint: tint
        )
    }

    private var jobsAndCacheTile: some View {
        let jobs = prefs.effectiveCompileJobs
        let subtitle: String
        if let result = buildResult {
            let total = result.cachedObjectCount + result.compiledFileCount
            if total > 0 {
                subtitle = "\(result.cachedObjectCount)/\(total) cached"
            } else {
                subtitle = "\(result.cachedObjectCount) cached"
            }
        } else {
            subtitle = prefs.lowMemoryMode ? "Low-Mem" : "Incremental"
        }

        return LCBuilderStatTile(
            title: "Jobs & Cache",
            value: "\(jobs) job\(jobs == 1 ? "" : "s")",
            subtitle: subtitle,
            systemImage: "cpu",
            tint: .purple
        )
    }

    // MARK: - Collapsible Phase Timings

    private var phaseTimingsDisclosure: some View {
        let maxSeconds = max(sortedPhaseTimings.map(\.durationSeconds).max() ?? 0.001, 0.001)

        return DisclosureGroup(isExpanded: $isPhaseTimingsExpanded) {
            VStack(spacing: 6) {
                ForEach(sortedPhaseTimings) { item in
                    let secs = max(0, item.durationSeconds)
                    LCBuilderPhaseTimingRow(
                        phase: item.name,
                        seconds: secs,
                        fraction: min(max(secs / maxSeconds, 0.04), 1.0)
                    )
                }
            }
            .padding(.top, 6)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chart.bar.xaxis")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Phase Timings (\(sortedPhaseTimings.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .rect(cornerRadius: 14, style: .continuous))
    }

    static func formatDuration(_ seconds: Double) -> String {
        if seconds < 1.0 {
            return "\(Int((max(0, seconds) * 1000).rounded())) ms"
        }
        return String(format: "%.1fs", seconds)
    }
}

// MARK: - Reusable Stat Tile & Phase Timing Bar

private struct LCBuilderStatTile: View {
    let title: String
    let value: String
    let subtitle: String
    let systemImage: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            Text(subtitle)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(tint == .orange ? Color.orange : Color.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .glassEffect(.regular, in: .rect(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(value), \(subtitle)")
    }
}

private struct LCBuilderPhaseTimingRow: View {
    let phase: String
    let seconds: Double
    let fraction: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(phase)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(LCBuilderTelemetryStrip.formatDuration(seconds))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.16))
                    Capsule()
                        .fill(Color.accentColor.gradient)
                        .frame(width: max(6, proxy.size.width * fraction))
                }
            }
            .frame(height: 5)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(phase): \(LCBuilderTelemetryStrip.formatDuration(seconds))")
    }
}
