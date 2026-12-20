//
//  LCDownloadView.swift
//  LiveContainerSwiftUI
//
//  Non-blocking Liquid Glass download pill bar and download queue sheet.
//

import SwiftUI
import UIKit

public struct LCDownloadPillBar: View {
    @EnvironmentObject private var downloadManager: LCDownloadManager

    private var summaryItem: LCDownloadTaskItem? {
        downloadManager.items.first(where: { $0.state.isActive })
            ?? downloadManager.items.first(where: { $0.state == .paused })
            ?? downloadManager.items.first
    }

    public var body: some View {
        VStack(spacing: 0) {
            if !downloadManager.isPillDismissed, let item = summaryItem {
                LCDownloadPillContent(item: item, totalCount: downloadManager.items.count)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: downloadManager.isPillDismissed)
    }
}

private struct LCDownloadPillContent: View {
    @EnvironmentObject private var downloadManager: LCDownloadManager
    let item: LCDownloadTaskItem
    let totalCount: Int

    private var liveProgress: Double {
        downloadManager.progressStore.progress(for: item.id)
    }

    private var subtitleText: String {
        switch item.state {
        case .downloading:
            let detail = downloadManager.progressStore.detail(for: item.id)
            let speed = downloadManager.progressStore.speedText(for: item.id)
            let base = detail.isEmpty ? item.statusText : detail
            if !speed.isEmpty {
                return "\(base) · \(speed)"
            }
            return base
        case .installing(let phase):
            let detail = downloadManager.progressStore.detail(for: item.id)
            return detail.isEmpty ? phase : detail
        default:
            return item.statusText
        }
    }

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                leadingIndicator
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.displayName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if totalCount > 1 {
                            Text("+\(totalCount - 1)")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.secondary.opacity(0.2), in: .capsule)
                        }
                    }
                    Text(subtitleText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .monospacedDigit()
                }

                Spacer(minLength: 8)

                trailingControl
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Capsule())
            .onTapGesture {
                downloadManager.isQueueSheetPresented = true
            }
            .glassEffect(.regular.interactive(), in: .capsule)
        }
    }

    @ViewBuilder
    private var leadingIndicator: some View {
        switch item.state {
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.red)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.green)
        case .installing, .queued:
            ProgressView()
                .controlSize(.small)
        case .downloading, .paused:
            ZStack {
                Circle()
                    .stroke(.secondary.opacity(0.25), lineWidth: 3)
                Circle()
                    .trim(from: 0, to: max(liveProgress, 0.04))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: item.state == .paused ? "pause" : "arrow.down")
                    .font(.caption2.bold())
            }
        }
    }

    @ViewBuilder
    private var trailingControl: some View {
        switch item.state {
        case .downloading:
            Button {
                downloadManager.pause(item)
            } label: {
                Image(systemName: "pause.fill")
                    .font(.caption.bold())
                    .padding(6)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Pause download")
        case .paused:
            Button {
                downloadManager.resume(item)
            } label: {
                Image(systemName: "play.fill")
                    .font(.caption.bold())
                    .padding(6)
            }
            .buttonStyle(.glassProminent)
            .accessibilityLabel("Resume download")
        case .queued, .installing:
            ProgressView()
                .controlSize(.small)
                .allowsHitTesting(false)
                .padding(.horizontal, 4)
        case .completed:
            Button {
                downloadManager.dismissPill(clearingCompletedOnly: true)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.bold())
                    .padding(6)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Dismiss")
        case .failed:
            Button {
                downloadManager.dismissPill(clearingCompletedOnly: false)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.bold())
                    .padding(6)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Dismiss")
        }
    }
}

public struct LCDownloadQueueSheet: View {
    @EnvironmentObject private var downloadManager: LCDownloadManager
    @Environment(\.dismiss) private var dismiss

    private var hasFailedItems: Bool {
        downloadManager.items.contains { $0.state.failedMessage != nil }
    }

    private var hasCompletedItems: Bool {
        downloadManager.items.contains { $0.state == .completed }
    }

    public var body: some View {
        NavigationStack {
            List {
                if downloadManager.items.isEmpty {
                    ContentUnavailableView(
                        "No Downloads",
                        systemImage: "arrow.down.circle",
                        description: Text("App and module downloads run in the background while you continue browsing.")
                    )
                } else {
                    ForEach(downloadManager.items) { item in
                        LCDownloadQueueRowView(item: item)
                            .swipeActions(edge: .trailing, allowsFullSwipe: item.state.isFinished) {
                                if item.state.isFinished || item.state == .paused {
                                    Button(role: .destructive) {
                                        downloadManager.removeFinishedItem(item)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                    }
                }
            }
            .navigationTitle("Downloads")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    if hasCompletedItems {
                        Button("Clear Completed") {
                            downloadManager.clearCompleted()
                        }
                    }
                    if hasFailedItems {
                        Button("Retry Failed") {
                            downloadManager.retryAllFailed()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("lc.common.done".loc) {
                        dismiss()
                    }
                }
            }
        }
    }
}

private struct LCDownloadQueueRowView: View {
    @EnvironmentObject private var downloadManager: LCDownloadManager
    let item: LCDownloadTaskItem

    private var liveProgress: Double {
        downloadManager.progressStore.progress(for: item.id)
    }

    private var liveDetailText: String {
        switch item.state {
        case .downloading:
            let detail = downloadManager.progressStore.detail(for: item.id)
            let speed = downloadManager.progressStore.speedText(for: item.id)
            let base = detail.isEmpty ? item.statusText : detail
            if !speed.isEmpty {
                return "\(base) · \(speed)"
            }
            return base
        case .installing(let phase):
            let detail = downloadManager.progressStore.detail(for: item.id)
            return detail.isEmpty ? phase : detail
        default:
            return item.statusText
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.displayName)
                    .font(.headline)
                    .lineLimit(1)
                Text(liveDetailText)
                    .font(.caption)
                    .foregroundStyle(item.state.failedMessage != nil ? .red : .secondary)
                    .lineLimit(2)
                    .monospacedDigit()
                switch item.state {
                case .downloading, .paused:
                    ProgressView(value: min(max(liveProgress, 0), 1))
                case .installing, .queued:
                    ProgressView()
                        .progressViewStyle(.linear)
                case .completed, .failed:
                    EmptyView()
                }
            }
            Spacer()
            actionButtons
        }
        .padding(.vertical, 4)
        .contextMenu {
            if let errorMsg = item.state.failedMessage {
                Button("Copy Error", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = errorMsg
                }
                Button("Retry", systemImage: "arrow.clockwise") {
                    downloadManager.retry(item)
                }
            }
            if item.state.isFinished || item.state == .paused {
                Button("Delete", systemImage: "trash", role: .destructive) {
                    downloadManager.removeFinishedItem(item)
                }
            }
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        switch item.state {
        case .downloading:
            HStack(spacing: 6) {
                Button {
                    downloadManager.pause(item)
                } label: {
                    Image(systemName: "pause.fill")
                }
                .buttonStyle(.glass)
                Button(role: .destructive) {
                    downloadManager.cancel(item)
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.glass)
            }
        case .paused:
            HStack(spacing: 6) {
                Button {
                    downloadManager.resume(item)
                } label: {
                    Image(systemName: "play.fill")
                }
                .buttonStyle(.glassProminent)
                Button(role: .destructive) {
                    downloadManager.cancel(item)
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.glass)
            }
        case .failed(let errorMsg):
            HStack(spacing: 6) {
                Button {
                    UIPasteboard.general.string = errorMsg
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.glass)
                .accessibilityLabel("Copy Error")
                Button("Retry") {
                    downloadManager.retry(item)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
            }
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .queued, .installing:
            ProgressView()
                .controlSize(.small)
        }
    }
}
