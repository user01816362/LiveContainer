//
//  LCBuilderDiagnosticsList.swift
//  LiveContainerSwiftUI
//
//  Filterable compiler/linker diagnostics list (All / Errors / Warnings)
//  with jump-to-line navigation, "Fix Errors with Agent" Liquid Glass CTA,
//  plus reusable Console build log viewer and build history row components.
//

import SwiftUI
import UIKit

private enum LCBuilderDiagnosticFilter: String, CaseIterable, Identifiable {
    case all, errors, warnings
    var id: String { rawValue }
}

struct LCBuilderDiagnosticsList: View {
    let diagnostics: [LCStudioDiagnostic]
    let buildSucceeded: Bool?
    let onJumpToDiagnostic: (String, Int) -> Void
    let onFixWithAgent: () -> Void

    @State private var filter: LCBuilderDiagnosticFilter = .all

    private var errorCount: Int {
        diagnostics.reduce(into: 0) { if $1.severity == .error { $0 += 1 } }
    }

    private var warningCount: Int {
        diagnostics.reduce(into: 0) { if $1.severity == .warning { $0 += 1 } }
    }

    private var filteredDiagnostics: [LCStudioDiagnostic] {
        switch filter {
        case .all: return diagnostics
        case .errors: return diagnostics.filter { $0.severity == .error }
        case .warnings: return diagnostics.filter { $0.severity == .warning }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Filter Diagnostics", selection: $filter) {
                Text("All (\(diagnostics.count))").tag(LCBuilderDiagnosticFilter.all)
                Text("Errors (\(errorCount))").tag(LCBuilderDiagnosticFilter.errors)
                Text("Warnings (\(warningCount))").tag(LCBuilderDiagnosticFilter.warnings)
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Filter Diagnostics")

            if errorCount > 0 || buildSucceeded == false {
                Button(action: onFixWithAgent) {
                    Label(
                        errorCount > 0
                            ? "Fix \(errorCount) Error\(errorCount == 1 ? "" : "s") with Agent"
                            : "Fix Build Failure with Agent",
                        systemImage: "sparkles"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .accessibilityHint("Opens the AI Agent floating panel with the build errors.")
            }

            if filteredDiagnostics.isEmpty {
                let title: String = switch filter {
                case .all: buildSucceeded == true ? "Clean Build — No Issues" : "No Diagnostics"
                case .errors: "No Compiler Errors"
                case .warnings: "No Compiler Warnings"
                }
                ContentUnavailableView(
                    title,
                    systemImage: buildSucceeded == true && filter != .warnings ? "checkmark.seal.fill" : "checkmark.circle",
                    description: Text(diagnostics.isEmpty ? "Build a project to inspect diagnostics here." : "Switch the filter above to view other severities.")
                )
                .padding(.vertical, 20)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(filteredDiagnostics) { diag in
                        LCBuilderDiagnosticRow(diagnostic: diag, onJump: onJumpToDiagnostic)
                    }
                }
            }
        }
    }
}

private struct LCBuilderDiagnosticRow: View {
    let diagnostic: LCStudioDiagnostic
    let onJump: (String, Int) -> Void

    private var tint: Color {
        switch diagnostic.severity {
        case .error: return .red
        case .warning: return .orange
        case .note: return .blue
        }
    }

    private var canJump: Bool {
        guard let path = diagnostic.filePath else { return false }
        return !path.isEmpty
    }

    var body: some View {
        Button {
            if let path = diagnostic.filePath, !path.isEmpty {
                onJump(path, max(1, diagnostic.line ?? 1))
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: diagnostic.severity.systemImage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(diagnostic.message)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if let location = diagnostic.locationText {
                        Text(location)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 4)
                if canJump {
                    Image(systemName: "arrow.up.right.square")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!canJump)
    }
}

// MARK: - Searchable Build Log & History Row

struct LCBuilderLogViewer: View {
    let rawLog: String
    let onCopy: () -> Void
    let onShare: (String) -> Void

    @State private var searchText = ""
    @State private var wrapLines = true

    private var filteredLog: String {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return rawLog }
        return rawLog
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.localizedCaseInsensitiveContains(query) }
            .joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Search build log…", text: $searchText)
                        .font(.caption)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .glassEffect(.regular, in: .capsule)

                Toggle(isOn: $wrapLines) {
                    Image(systemName: wrapLines ? "text.word.spacing" : "arrow.left.and.right.text.vertical")
                }
                .toggleStyle(.button)
                .buttonStyle(.glass)
                .controlSize(.small)
                .accessibilityLabel("Wrap Log Lines")

                Button(action: onCopy) { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .disabled(rawLog.isEmpty)
                    .accessibilityLabel("Copy Build Log")

                Button { onShare(rawLog) } label: { Image(systemName: "square.and.arrow.up") }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .disabled(rawLog.isEmpty)
                    .accessibilityLabel("Share Build Log")
            }

            if filteredLog.isEmpty {
                ContentUnavailableView(
                    rawLog.isEmpty ? "No Build Log Yet" : "No Matching Lines",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text(rawLog.isEmpty ? "Run a build to capture compiler and linker output." : "Try a different search query.")
                )
                .padding(.vertical, 20)
            } else {
                let textView = Text(filteredLog)
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)

                Group {
                    if wrapLines {
                        textView
                    } else {
                        ScrollView(.horizontal) {
                            textView.fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
                .glassEffect(.regular, in: .rect(cornerRadius: 14, style: .continuous))
            }
        }
    }
}

struct LCBuilderHistoryRow: View {
    let result: LCStudioBuildResult

    private var memoryDeltaText: String? {
        guard result.memoryBeforeBytes > 0 || result.memoryAfterBytes > 0 else { return nil }
        let deltaMB = Double(Int64(clamping: result.memoryAfterBytes) - Int64(clamping: result.memoryBeforeBytes)) / 1_048_576.0
        return "Δ \(deltaMB >= 0 ? "+" : "")\(String(format: "%.1f", deltaMB)) MB"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: result.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(result.succeeded ? Color.green : Color.red)
                .padding(.top, 2)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(result.summaryText)
                    .font(.caption.weight(.semibold))
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(result.backendUsed)
                    Text("•")
                    Text(LCBuilderTelemetryStrip.formatDuration(result.durationSeconds)).monospacedDigit()
                    if let delta = memoryDeltaText {
                        Text("•")
                        Text(delta).monospacedDigit()
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(result.timestamp.formatted(date: .omitted, time: .shortened))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .glassEffect(.regular, in: .rect(cornerRadius: 12, style: .continuous))
    }
}
