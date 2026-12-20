//
//  LCDumpFileReaderSheet.swift
//  LiveContainerSwiftUI
//
//  Monospaced selectable code/text sheet for reading dumped files with
//  pagination, Copy, Share, and Ask Agent actions.
//

import SwiftUI
import UIKit

// MARK: - Monospaced File & Header Reader Sheet

/// Monospaced selectable code/text sheet for reading dumped `.h`, `.swift`,
/// `.json`, `.txt`, and `.md` files with pagination, Copy, Share, and Ask Agent actions.
struct LCDumpFileReaderSheet: View {
    let dumpId: String
    let title: String
    let relativePath: String
    let onAskAgent: ((String) -> Void)?

    private let store = LCDumpStore.shared
    private let pageLineCount = 400
    @Environment(\.dismiss) private var dismiss

    @State private var content = ""
    @State private var nextStartLine = 1
    @State private var canLoadMore = false
    @State private var isLoading = true
    @State private var isLoadingMore = false
    @State private var wrapLines = false
    @State private var copied = false
    @State private var loadError: String?
    @State private var shareItem: LCDumpShareItem?
    @State private var shareError: String?

    init(
        dumpId: String,
        title: String,
        relativePath: String,
        onAskAgent: ((String) -> Void)? = nil
    ) {
        self.dumpId = dumpId
        self.title = title
        self.relativePath = relativePath
        self.onAskAgent = onAskAgent
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(relativePath)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button {
                        wrapLines.toggle()
                    } label: {
                        Label(wrapLines ? "Wrapped" : "No Wrap", systemImage: wrapLines ? "text.justify.left" : "arrow.left.and.right.text.vertical")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)

                if isLoading && content.isEmpty {
                    ProgressView("Reading file…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let loadError, content.isEmpty {
                    ContentUnavailableView(
                        "Unable to Read File",
                        systemImage: "doc.text.magnifyingglass",
                        description: Text(loadError)
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(wrapLines ? [.vertical] : [.vertical, .horizontal]) {
                        VStack(alignment: .leading, spacing: 14) {
                            Text(content.isEmpty ? "(Empty file)" : content)
                                .font(.caption.monospaced())
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: !wrapLines, vertical: false)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            if canLoadMore {
                                Button {
                                    Task { await loadNextPage() }
                                } label: {
                                    if isLoadingMore {
                                        ProgressView()
                                    } else {
                                        Label("Load Next \(pageLineCount) Lines", systemImage: "arrow.down.circle")
                                            .font(.subheadline.weight(.semibold))
                                    }
                                }
                                .buttonStyle(.bordered)
                                .fixedSize()
                                .disabled(isLoadingMore)
                            }
                        }
                        .padding()
                    }
                    .environment(\.layoutDirection, .leftToRight)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if let onAskAgent {
                        Button {
                            let prompt = "Inspect `\(relativePath)` inside binary dump `\(dumpId)` and explain its key symbols, methods, or findings."
                            dismiss()
                            onAskAgent(prompt)
                        } label: {
                            Image(systemName: "sparkles")
                        }
                        .accessibilityLabel("Ask Agent About File")
                    }

                    Button {
                        UIPasteboard.general.string = content
                        copied = true
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    }
                    .disabled(content.isEmpty)
                    .accessibilityLabel(copied ? "Copied" : "Copy File Contents")

                    Button {
                        Task { await shareFile() }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .disabled(isLoading && content.isEmpty)
                    .accessibilityLabel("Share File")
                }
            }
            .sheet(item: $shareItem) { item in
                ActivityViewController(activityItems: [item.url])
                    .presentationDetents([.medium, .large])
            }
            .alert("Share Failed", item: $shareError) { _ in
                Button("lc.common.ok".loc, role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .task(id: "\(dumpId)|\(relativePath)") {
                let lower = relativePath.lowercased()
                wrapLines = lower.hasSuffix(".md") || lower.hasSuffix(".json") || lower.hasSuffix(".txt")
                await loadInitialContent()
            }
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(1.4))
                guard !Task.isCancelled else { return }
                copied = false
            }
        }
    }

    private func loadInitialContent() async {
        isLoading = true
        loadError = nil
        content = ""
        nextStartLine = 1
        canLoadMore = false
        defer { isLoading = false }

        do {
            let page = try await store.readRelativeTextPage(
                dumpId: dumpId,
                relativePath: relativePath,
                maxLines: pageLineCount,
                startLine: 1
            )
            guard !Task.isCancelled else { return }
            content = page.text
            nextStartLine = page.nextStartLine
            canLoadMore = page.hasMore
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
    }

    private func loadNextPage() async {
        guard !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await store.readRelativeTextPage(
                dumpId: dumpId,
                relativePath: relativePath,
                maxLines: pageLineCount,
                startLine: nextStartLine
            )
            guard !Task.isCancelled else { return }
            if page.lineCount == 0 {
                canLoadMore = false
            } else {
                if !content.isEmpty && !content.hasSuffix("\n") {
                    content.append("\n")
                }
                content.append(page.text)
                nextStartLine = page.nextStartLine
                canLoadMore = page.hasMore
            }
        } catch {
            shareError = error.localizedDescription
        }
    }

    private func shareFile() async {
        let suggestedName = (relativePath as NSString).lastPathComponent.isEmpty
            ? "\(title).txt"
            : (relativePath as NSString).lastPathComponent
        do {
            let url = try await store.copyRelativeFileForSharing(
                dumpId: dumpId,
                relativePath: relativePath,
                suggestedName: suggestedName
            )
            shareItem = LCDumpShareItem(url: url)
        } catch {
            shareError = error.localizedDescription
        }
    }
}
