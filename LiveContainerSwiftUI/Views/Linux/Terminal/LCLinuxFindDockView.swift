//
//  LCLinuxFindDockView.swift
//  LiveContainerSwiftUI
//
//  Native Liquid Glass `GlassEffectContainer` Find-in-Scrollback dock
//  driving Ghostty's scrollback search actions (`search:<needle>`,
//  `navigate_search:previous`, `navigate_search:next`, `end_search`).
//

import SwiftUI

struct LCLinuxFindDockView: View {
    let handle: LCLinuxTerminalSurfaceHandle
    let onDismiss: () -> Void

    @AppStorage("LCLinuxTerminalSearchHistory") private var rawSearchHistory: String = ""
    @State private var query: String = ""
    @FocusState private var isFieldFocused: Bool

    private var recentQueries: [String] {
        rawSearchHistory
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
    }

    private var matchSummary: String? {
        guard !query.isEmpty, let total = handle.totalMatches else { return nil }
        if total == 0 {
            return "0"
        }
        if let selected = handle.selectedMatch {
            return "\(selected + 1)/\(total)"
        }
        return "\(total)"
    }

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    TextField("Find in scrollback", text: $query)
                        .font(.system(.subheadline, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .focused($isFieldFocused)
                        .onSubmit {
                            recordHistory(query)
                            handle.search(query)
                            handle.navigateNext()
                        }
                        .onChange(of: query) { _, newValue in
                            handle.search(newValue)
                        }

                    if let matchSummary {
                        Text(matchSummary)
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                    }

                    if !query.isEmpty {
                        Button {
                            query = ""
                            handle.search("")
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search text")
                    }

                    if !recentQueries.isEmpty {
                        Menu {
                            ForEach(recentQueries, id: \.self) { recent in
                                Button(recent) {
                                    query = recent
                                    handle.search(recent)
                                }
                            }
                            Divider()
                            Button("Clear History", role: .destructive) {
                                rawSearchHistory = ""
                            }
                        } label: {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityLabel("Recent searches")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: .capsule)

                HStack(spacing: 2) {
                    Button {
                        recordHistory(query)
                        handle.navigatePrevious()
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.subheadline.weight(.semibold))
                            .frame(minWidth: 40, minHeight: 40)
                            .contentShape(Rectangle())
                    }
                    .disabled(query.isEmpty)
                    .accessibilityLabel("Previous match")

                    Button {
                        recordHistory(query)
                        handle.navigateNext()
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.subheadline.weight(.semibold))
                            .frame(minWidth: 40, minHeight: 40)
                            .contentShape(Rectangle())
                    }
                    .disabled(query.isEmpty)
                    .accessibilityLabel("Next match")
                }
                .padding(.horizontal, 4)
                .glassEffect(.regular, in: .capsule)

                Button {
                    handle.endSearch()
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .frame(minWidth: 40, minHeight: 40)
                        .contentShape(Circle())
                }
                .glassEffect(.regular, in: .circle)
                .accessibilityLabel("Close Find")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .onAppear {
            handle.startSearch()
            isFieldFocused = true
        }
        .onDisappear {
            if handle.isSearching {
                handle.endSearch()
            }
        }
    }

    private func recordHistory(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var items = recentQueries.filter { $0 != trimmed }
        items.insert(trimmed, at: 0)
        if items.count > 10 {
            items = Array(items.prefix(10))
        }
        rawSearchHistory = items.joined(separator: "\n")
    }
}
