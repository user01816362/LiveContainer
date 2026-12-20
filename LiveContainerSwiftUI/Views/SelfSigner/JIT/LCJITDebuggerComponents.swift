//
//  LCJITDebuggerComponents.swift
//  LiveContainerSwiftUI
//
//  Modular Liquid Glass UI components for the built-in JIT Debugger:
//  Active Session Hero Card with live TXM telemetry, LiveContainer &
//  Device App rows with real app icons, and a filterable live console.
//

import SwiftUI
import UIKit

// MARK: - Scope, Filter & Console Enums

enum LCJITDebuggerScope: String, CaseIterable, Identifiable, Sendable {
    case liveContainer = "LiveContainer"
    case deviceApps = "Device Apps"

    var id: String { rawValue }
}

enum LCJITDeviceAppFilter: String, CaseIterable, Identifiable, Sendable {
    case debuggableOnly = "Debuggable Only"
    case allUserApps = "All User Apps"
    case includeSystem = "Include System"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .debuggableOnly: "hammer.fill"
        case .allUserApps: "square.grid.2x2"
        case .includeSystem: "gearshape.2"
        }
    }
}

enum LCJITConsoleFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case txm = "TXM"
    case errors = "Errors"

    var id: String { rawValue }
}

// MARK: - Running LiveProcess Snapshot

struct LCJITRunningLiveProcess: Identifiable {
    let id: String
    let pid: Int
    let appName: String
    let bundleID: String
    let appInfo: LCAppInfo?
    let jitScript: String?
}

// MARK: - Rounded App Icon Tile

struct LCJITAppIconView: View {
    let image: UIImage?
    let fallbackSymbol: String
    let fallbackTint: Color
    var size: CGFloat = 38
    var cornerRadius: CGFloat = 9

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(fallbackTint.opacity(0.14))
                    Image(systemName: fallbackSymbol)
                        .font(.system(size: size * 0.46, weight: .semibold))
                        .foregroundStyle(fallbackTint)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .accessibilityHidden(true)
    }
}

// MARK: - Pulsing Live Dot

private struct LCJITPulsingIndicator: View {
    let color: Color
    @State private var isPulsing = false

    var body: some View {
        ZStack {
            Circle()
                .fill(color.opacity(0.38))
                .frame(width: 14, height: 14)
                .scaleEffect(isPulsing ? 1.35 : 0.75)
                .opacity(isPulsing ? 0.0 : 0.85)
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
                .overlay(
                    Circle()
                        .strokeBorder(Color.white.opacity(0.85), lineWidth: 1.2)
                )
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: false)) {
                isPulsing = true
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Active Session Hero Card

struct LCJITSessionHeroCard: View {
    let jitService: LCBuiltInJITService
    let activeIcon: UIImage?
    let onDetach: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                ZStack(alignment: .bottomTrailing) {
                    LCJITAppIconView(
                        image: isActiveState ? activeIcon : nil,
                        fallbackSymbol: sessionIconName,
                        fallbackTint: sessionTint,
                        size: 46,
                        cornerRadius: 11
                    )
                    if isActiveState {
                        LCJITPulsingIndicator(color: .green)
                            .offset(x: 4, y: 4)
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(sessionHeadline)
                        .font(.headline)
                        .lineLimit(1)
                    Text(sessionSubtitle)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 4) {
                    LCStatusPill(
                        text: sessionPillText,
                        tint: sessionTint,
                        font: .caption.weight(.semibold),
                        horizontalPadding: 9,
                        verticalPadding: 4
                    )
                    if case .active(let pid, _, _, _) = jitService.state {
                        LCStatusPill(
                            text: "PID \(pid)",
                            tint: .blue,
                            font: .caption2.monospacedDigit().weight(.semibold),
                            horizontalPadding: 7,
                            verticalPadding: 2
                        )
                    }
                }
            }

            switch jitService.state {
            case .idle:
                EmptyView()

            case .connecting(let detail), .attaching(let detail):
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            case .active(_, let bundleID, _, let mode):
                activeTelemetryStrip
                activeMetadataRow(bundleID: bundleID, mode: mode)

                GlassEffectContainer {
                    Button(role: .destructive, action: onDetach) {
                        HStack(spacing: 6) {
                            Image(systemName: "eject.circle.fill")
                            Text("Detach Debugger")
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    .tint(.red)
                    .controlSize(.large)
                    .disabled(jitService.isBusy)
                }

            case .failed(let reason):
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(Color.red)
                        .accessibilityHidden(true)
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(Color.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var activeTelemetryStrip: some View {
        HStack(spacing: 8) {
            telemetryCell(title: "Elapsed") {
                if let startedAt = jitService.sessionStartedAt {
                    Text(startedAt, style: .timer)
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .lineLimit(1)
                } else {
                    Text("0:00")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .lineLimit(1)
                }
            }

            telemetryCell(title: "Regions / Pages") {
                Text("\(jitService.preparedRegionCount) / \(jitService.preparedPageCount)")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            telemetryCell(title: "Prepared") {
                Text(formattedPreparedMemory)
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
    }

    private func telemetryCell<Content: View>(
        title: String,
        @ViewBuilder value: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
            value()
                .foregroundStyle(Color.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func activeMetadataRow(bundleID: String, mode: String) -> some View {
        HStack(spacing: 8) {
            Text(bundleID)
                .font(.caption2.monospaced())
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)

            Spacer(minLength: 4)

            LCStatusPill(
                text: mode,
                systemImage: "cpu",
                tint: .green,
                horizontalPadding: 7,
                verticalPadding: 2.5
            )
        }
        .padding(.horizontal, 2)
    }

    private var formattedPreparedMemory: String {
        guard jitService.preparedBytes > 0 else { return "0 MB" }
        let mb = Double(jitService.preparedBytes) / (1024.0 * 1024.0)
        if mb >= 1.0 {
            return String(format: "%.1f MB", mb)
        }
        return ByteCountFormatter.string(
            fromByteCount: Int64(clamping: jitService.preparedBytes),
            countStyle: .memory
        )
    }

    private var isActiveState: Bool {
        if case .active = jitService.state { return true }
        return false
    }

    private var sessionIconName: String {
        switch jitService.state {
        case .idle: "bolt.shield.fill"
        case .connecting, .attaching: "bolt.horizontal.circle.fill"
        case .active: "bolt.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    private var sessionTint: Color {
        switch jitService.state {
        case .idle: Color.secondary
        case .connecting, .attaching: Color.blue
        case .active: Color.green
        case .failed: Color.red
        }
    }

    private var sessionHeadline: String {
        switch jitService.state {
        case .idle: "JIT Debugger Ready"
        case .connecting: "Connecting Tunnel…"
        case .attaching: "Attaching Debugger…"
        case .active(_, _, let appName, _): appName
        case .failed: "JIT Attach Failed"
        }
    }

    private var sessionSubtitle: String {
        switch jitService.state {
        case .idle: "Attach to a LiveProcess or launch a debuggable device app."
        case .connecting(let msg), .attaching(let msg): msg
        case .active: "On-device TXM / loopback debugger attached"
        case .failed: "Review the message below or inspect the live console."
        }
    }

    private var sessionPillText: String {
        switch jitService.state {
        case .idle: "Idle"
        case .connecting: "Connecting"
        case .attaching: "Attaching"
        case .active: "Active"
        case .failed: "Failed"
        }
    }
}

// MARK: - Running LiveProcess Row

struct LCJITRunningProcessRow: View {
    let process: LCJITRunningLiveProcess
    let icon: UIImage?
    let isActive: Bool
    let isAttachDisabled: Bool
    let onAttach: () -> Void

    var body: some View {
        HStack(spacing: 11) {
            LCJITAppIconView(
                image: icon,
                fallbackSymbol: "app.badge.checkmark.fill",
                fallbackTint: .blue,
                size: 38,
                cornerRadius: 9
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(process.appName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    LCStatusPill(
                        text: "PID \(process.pid)",
                        tint: .teal,
                        font: .caption2.monospacedDigit().weight(.semibold),
                        horizontalPadding: 6,
                        verticalPadding: 1.5
                    )
                }
                Text(process.bundleID)
                    .font(.caption2.monospaced())
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            if isActive {
                LCStatusPill(
                    text: "Active",
                    systemImage: "checkmark.circle.fill",
                    tint: .green,
                    font: .caption.weight(.semibold),
                    horizontalPadding: 8,
                    verticalPadding: 4
                )
            } else {
                Button(action: onAttach) {
                    HStack(spacing: 5) {
                        Image(systemName: "bolt.fill")
                        Text("Attach JIT")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                }
                .buttonStyle(.glassProminent)
                .tint(.blue)
                .controlSize(.small)
                .disabled(isAttachDisabled)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - LiveContainer Guest App Row

struct LCJITLiveContainerAppRow: View {
    @ObservedObject var app: LCAppModel
    let icon: UIImage?
    let isActive: Bool
    let isRunDisabled: Bool
    let onRun: () -> Void

    var body: some View {
        HStack(spacing: 11) {
            LCJITAppIconView(
                image: icon,
                fallbackSymbol: "app.fill",
                fallbackTint: .indigo,
                size: 38,
                cornerRadius: 9
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(app.displayName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if isActive {
                        LCStatusPill(text: "Active", tint: .green, horizontalPadding: 6, verticalPadding: 1.5)
                    }
                    if app.uiIsJITNeeded {
                        LCStatusPill(text: "JIT", tint: .orange, horizontalPadding: 6, verticalPadding: 1.5)
                    }
                    if app.uiIs32bit {
                        LCStatusPill(text: "32-bit", tint: .purple, horizontalPadding: 6, verticalPadding: 1.5)
                    }
                    if app.uiDontSign {
                        LCStatusPill(text: "Unsigned", tint: .indigo, horizontalPadding: 6, verticalPadding: 1.5)
                    }
                }
                Text("v\(app.version) • \(app.bundleIdentifier)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            if app.isAppRunning {
                ProgressView()
                    .controlSize(.small)
                    .padding(.horizontal, 8)
            } else {
                Button(action: onRun) {
                    HStack(spacing: 5) {
                        Image(systemName: "play.fill")
                        Text("Run")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                }
                .buttonStyle(.glassProminent)
                .tint(.blue)
                .controlSize(.small)
                .disabled(isRunDisabled)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Device External App Row

struct LCJITExternalAppRow: View {
    let app: LCBuiltInJITService.ExternalInstalledApp
    let icon: UIImage?
    let runningPID: Int?
    let isLaunchDisabled: Bool
    let isActiveApp: Bool
    let onLaunch: () -> Void
    let onAttachRunning: (Int) -> Void
    let onCopyBundleID: () -> Void

    var body: some View {
        HStack(spacing: 11) {
            LCJITAppIconView(
                image: icon,
                fallbackSymbol: app.isDeveloperApp ? "hammer.fill" : "app.fill",
                fallbackTint: app.isDeveloperApp ? .blue : Color.secondary,
                size: 38,
                cornerRadius: 9
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(app.displayName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if isActiveApp {
                        LCStatusPill(text: "Active", tint: .green, horizontalPadding: 6, verticalPadding: 1.5)
                    }
                    if let pid = runningPID {
                        LCStatusPill(
                            text: "PID \(pid)",
                            tint: .teal,
                            font: .caption2.monospacedDigit().weight(.semibold),
                            horizontalPadding: 6,
                            verticalPadding: 1.5
                        )
                    }
                    if !app.isDeveloperApp {
                        LCStatusPill(
                            text: app.isSystemApp ? "System" : "Not Debuggable",
                            tint: app.isSystemApp ? Color.secondary : .orange,
                            horizontalPadding: 6,
                            verticalPadding: 1.5
                        )
                    }
                }
                Text(app.version.isEmpty ? app.bundleID : "v\(app.version) • \(app.bundleID)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            Button(action: onLaunch) {
                HStack(spacing: 5) {
                    Image(systemName: "bolt.fill")
                    Text("Launch")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            }
            .buttonStyle(.glassProminent)
            .tint(app.isDeveloperApp ? .blue : .orange)
            .controlSize(.small)
            .disabled(isLaunchDisabled)
        }
        .padding(.vertical, 2)
        .contextMenu {
            if let pid = runningPID {
                Button {
                    onAttachRunning(pid)
                } label: {
                    Label("Attach to Running PID \(pid)", systemImage: "ladybug.fill")
                }
                .disabled(isLaunchDisabled)
            }

            Button {
                onCopyBundleID()
            } label: {
                Label("Copy Bundle ID", systemImage: "doc.on.doc")
            }
        }
    }
}

// MARK: - Collapsible Filterable Live Console

struct LCJITLiveConsoleSection: View {
    let logs: [String]
    @Binding var isExpanded: Bool
    @Binding var filter: LCJITConsoleFilter
    let didCopyLogs: Bool
    let onCopy: () -> Void
    let onClear: () -> Void

    private var filteredLogs: [(offset: Int, line: String)] {
        let indexed = Array(logs.enumerated()).map { (offset: $0.offset, line: $0.element) }
        switch filter {
        case .all:
            return indexed
        case .txm:
            return indexed.filter { Self.isTXMLine($0.line) }
        case .errors:
            return indexed.filter { Self.isErrorLine($0.line) }
        }
    }

    var body: some View {
        Section {
            DisclosureGroup(isExpanded: $isExpanded) {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Console Filter", selection: $filter) {
                        ForEach(LCJITConsoleFilter.allCases) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)

                    HStack(spacing: 8) {
                        Button(action: onCopy) {
                            HStack(spacing: 5) {
                                Image(systemName: didCopyLogs ? "checkmark" : "doc.on.doc")
                                Text(didCopyLogs ? "Copied" : "Copy")
                            }
                            .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(logs.isEmpty)

                        Button(role: .destructive, action: onClear) {
                            HStack(spacing: 5) {
                                Image(systemName: "trash")
                                Text("Clear")
                            }
                            .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.glass)
                        .tint(.red)
                        .controlSize(.small)
                        .disabled(logs.isEmpty)

                        Spacer()

                        Text("\(filteredLogs.count) / \(logs.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                    }

                    if filteredLogs.isEmpty {
                        Text(logs.isEmpty ? "No console output yet." : "No log entries match '\(filter.rawValue)'.")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                            .padding(.vertical, 6)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(filteredLogs, id: \.offset) { entry in
                                    Text(entry.line)
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(Self.lineColor(entry.line))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                        .frame(maxHeight: 230)
                    }
                }
                .padding(.vertical, 4)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "terminal")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.blue)
                        .accessibilityHidden(true)
                    Text("Live Console")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    if !logs.isEmpty {
                        LCStatusPill(
                            text: "\(logs.count)",
                            tint: Color.secondary,
                            font: .caption2.monospacedDigit().weight(.semibold)
                        )
                    }
                }
            }
        }
    }

    private static func isErrorLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        return lower.contains("error")
            || lower.contains("failed")
            || lower.contains("blocked")
            || lower.contains("cannot attach")
            || lower.contains("denied")
            || lower.contains("refused")
    }

    private static func isTXMLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        return lower.contains("prepared")
            || lower.contains("txm")
            || lower.contains("brk")
            || lower.contains("page")
            || lower.contains("allocated rx")
            || lower.contains("cmd_")
            || lower.contains("universal")
    }

    private static func lineColor(_ line: String) -> Color {
        if isErrorLine(line) {
            return Color.red
        }
        let lower = line.lowercased()
        if lower.contains("prepared") || lower.contains("jit active") || lower.contains("attached to pid") {
            return Color.green
        }
        if lower.contains("warning") || lower.contains("notice") {
            return Color.orange
        }
        return Color.secondary
    }
}
