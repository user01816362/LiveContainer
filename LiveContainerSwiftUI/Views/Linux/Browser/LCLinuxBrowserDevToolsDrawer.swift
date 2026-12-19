//
//  LCLinuxBrowserDevToolsDrawer.swift
//  LiveContainerSwiftUI
//
//  Collapsible DevTools inspector drawer (Console, Network, JS REPL) for the
//  Linux Workspace Browser.
//

import SwiftUI
import UIKit

enum LCBrowserDevToolsTab: String, CaseIterable, Identifiable {
    case console = "Console"
    case network = "Network"
    case repl = "REPL"

    var id: String { rawValue }
}

struct LCLinuxBrowserDevToolsDrawer: View {
    let tab: LCLinuxBrowserTabModel
    let browserManager: LCLinuxBrowserManager
    @Binding var selectedTab: LCBrowserDevToolsTab
    let onClose: () -> Void

    @State private var replInput: String = ""
    @State private var isEvaluatingREPL = false
    @State private var copiedFeedback = false

    var body: some View {
        VStack(spacing: 0) {
            Divider()

            HStack(spacing: 8) {
                Picker("DevTools Panel", selection: $selectedTab) {
                    ForEach(LCBrowserDevToolsTab.allCases) { panel in
                        Text(segmentTitle(for: panel)).tag(panel)
                    }
                }
                .pickerStyle(.segmented)

                if selectedTab != .repl {
                    Button {
                        copyCurrentPanel()
                    } label: {
                        Image(systemName: copiedFeedback ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("Copy Logs")
                }

                Button {
                    clearCurrentPanel()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Clear Panel")

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Close DevTools")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider()

            Group {
                switch selectedTab {
                case .console:
                    consoleInspectorList(entries: tab.consoleLogs)
                case .network:
                    networkInspectorList(entries: tab.networkLogs)
                case .repl:
                    replInspectorView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(.ultraThinMaterial)
        .glassEffect(.regular, in: .rect(cornerRadius: 0))
    }

    private func segmentTitle(for panel: LCBrowserDevToolsTab) -> String {
        switch panel {
        case .console:
            return tab.consoleLogs.isEmpty ? "Console" : "Console (\(tab.consoleLogs.count))"
        case .network:
            return tab.networkLogs.isEmpty ? "Network" : "Network (\(tab.networkLogs.count))"
        case .repl:
            return "REPL"
        }
    }

    // MARK: - Console Panel

    @ViewBuilder
    private func consoleInspectorList(entries: [LCBrowserConsoleEntry]) -> some View {
        if entries.isEmpty {
            ContentUnavailableView {
                Label("No Console Logs", systemImage: "text.alignleft")
                    .font(.subheadline)
            } description: {
                Text("console.log, warn, error, and uncaught exceptions appear here.")
                    .font(.caption)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(entries.reversed()) { entry in
                        HStack(alignment: .top, spacing: 6) {
                            Text(entry.level.rawValue.uppercased())
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(consoleLevelColor(entry.level))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(consoleLevelColor(entry.level).opacity(0.14), in: RoundedRectangle(cornerRadius: 4))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.message)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(entry.level == .error ? .red : .primary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                HStack(spacing: 6) {
                                    Text(entry.timestamp, format: .dateTime.hour().minute().second())
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                    if !entry.source.isEmpty {
                                        Text(entry.source)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            entry.level == .error
                                ? Color.red.opacity(0.06)
                                : (entry.level == .warn ? Color.orange.opacity(0.06) : Color.clear)
                        )
                        Divider()
                    }
                }
            }
        }
    }

    // MARK: - Network Panel

    @ViewBuilder
    private func networkInspectorList(entries: [LCBrowserNetworkEntry]) -> some View {
        if entries.isEmpty {
            ContentUnavailableView {
                Label("No Network Requests", systemImage: "network")
                    .font(.subheadline)
            } description: {
                Text("fetch() and XMLHttpRequest traffic appears here.")
                    .font(.caption)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(entries.reversed()) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(entry.method)
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.primary)

                                Text(entry.status == 0 ? "ERR" : "\(entry.status)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(networkStatusColor(entry.status))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(networkStatusColor(entry.status).opacity(0.14), in: RoundedRectangle(cornerRadius: 4))

                                Text(entry.kind.rawValue.uppercased())
                                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.secondary)

                                Spacer()

                                Text("\(entry.durationMs) ms")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }

                            Text(entry.url)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .textSelection(.enabled)

                            if let err = entry.error, !err.isEmpty {
                                Text(err)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.red)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        Divider()
                    }
                }
            }
        }
    }

    // MARK: - JS REPL Panel

    private var replInspectorView: some View {
        VStack(spacing: 0) {
            if tab.replHistory.isEmpty {
                ContentUnavailableView {
                    Label("JavaScript REPL", systemImage: "chevron.left.forwardslash.chevron.right")
                        .font(.subheadline)
                } description: {
                    Text("Evaluate JavaScript live against \(tab.displayTitle).")
                        .font(.caption)
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(tab.replHistory.reversed()) { item in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("> \(item.expression)")
                                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                Text(item.output)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(item.isError ? .red : .primary)
                                    .textSelection(.enabled)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            Divider()
                        }
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                Text(">")
                    .font(.system(.subheadline, design: .monospaced).weight(.bold))
                    .foregroundStyle(Color.accentColor)

                TextField("document.title", text: $replInput)
                    .font(.system(.caption, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.send)
                    .onSubmit {
                        runREPLExpression()
                    }

                Button {
                    runREPLExpression()
                } label: {
                    if isEvaluatingREPL {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "play.fill")
                            .font(.caption.weight(.bold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(replInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isEvaluatingREPL)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        }
    }

    // MARK: - Actions & Styling

    private func runREPLExpression() {
        let expr = replInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expr.isEmpty else { return }
        let targetTab = tab
        replInput = ""
        isEvaluatingREPL = true
        Task { @MainActor in
            defer { isEvaluatingREPL = false }
            do {
                let output = try await browserManager.evaluateJavaScript(expr, tabId: targetTab.id)
                targetTab.appendREPL(expression: expr, output: output, isError: false)
            } catch {
                targetTab.appendREPL(expression: expr, output: error.localizedDescription, isError: true)
            }
        }
    }

    private func copyCurrentPanel() {
        let text: String
        switch selectedTab {
        case .console:
            text = tab.consoleLogs.map { "[\($0.level.rawValue.uppercased())] \($0.message)" }.joined(separator: "\n")
        case .network:
            text = tab.networkLogs.map { "\($0.method) \($0.status) \($0.durationMs)ms \($0.url)" }.joined(separator: "\n")
        case .repl:
            text = tab.replHistory.map { "> \($0.expression)\n\($0.output)" }.joined(separator: "\n")
        }
        guard !text.isEmpty else { return }
        UIPasteboard.general.string = text
        copiedFeedback = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            copiedFeedback = false
        }
    }

    private func clearCurrentPanel() {
        switch selectedTab {
        case .console:
            tab.clearConsole()
        case .network:
            tab.clearNetwork()
        case .repl:
            tab.clearREPL()
        }
    }

    private func consoleLevelColor(_ level: LCBrowserConsoleLevel) -> Color {
        switch level {
        case .log: return .primary
        case .info: return .blue
        case .warn: return .orange
        case .error: return .red
        case .debug: return .secondary
        }
    }

    private func networkStatusColor(_ status: Int) -> Color {
        switch status {
        case 200..<300: return .green
        case 300..<400: return .blue
        case 400..<600, 0: return .red
        default: return .secondary
        }
    }
}
