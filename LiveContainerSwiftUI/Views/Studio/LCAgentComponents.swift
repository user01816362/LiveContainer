//
//  LCAgentComponents.swift
//  LiveContainerSwiftUI
//
//  Liquid Glass reusable components & modal sheets for the LiveContainer Studio
//  AI Agent: top-bar Studio trigger, TabView MiniPlayer status accessory,
//  block-level streaming-safe Markdown & syntax-highlighted code cards, off-main
//  image cache & preview, live streaming write preview, WCAG-accessible unified
//  diff cards, expandable tool call cards, collapsible thinking blocks,
//  interactive ask_user cards, queued steer chips, contextual recovery banners,
//  shared model picker rows, and Session History / APFS Checkpoint / Fresh-Eyes
//  Review sheets.
//

import Photos
import SwiftUI
import UIKit

// MARK: - Formatting & Parsing Helpers

enum LCAgentDisplayHelpers {
    nonisolated static func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        return nonEmpty(value)
    }

    nonisolated static func unwrapThread(_ thread: LCAgentSessionThread) -> LCAgentSessionThread? {
        thread
    }

    nonisolated static func unwrapThread(_ thread: LCAgentSessionThread?) -> LCAgentSessionThread? {
        thread
    }

    nonisolated static func formatTimestamp(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    nonisolated static func formatTimeOnly(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    nonisolated static func formatDuration(_ seconds: Double) -> String {
        if seconds < 1.0 {
            return "\(Int((seconds * 1000).rounded()))ms"
        }
        return String(format: "%.1fs", seconds)
    }

    nonisolated static func formatElapsed(from start: Date, to end: Date = Date()) -> String {
        let totalSeconds = max(0, Int(end.timeIntervalSince(start)))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    nonisolated static func formatTokenCount(_ tokens: Int, includeUnit: Bool = true) -> String {
        let suffix = includeUnit ? " tok" : ""
        if tokens >= 1_000_000 {
            return String(format: "%.1fM%@", Double(tokens) / 1_000_000.0, suffix)
        }
        if tokens >= 1_000 {
            let value = Double(tokens) / 1_000.0
            if value >= 100 {
                return "\(tokens / 1_000)k\(suffix)"
            }
            return String(format: "%.1fk%@", value, suffix)
        }
        return "\(tokens)\(suffix)"
    }

    nonisolated static func formatContextWindow(_ tokens: Int) -> String {
        if tokens >= 1_000_000 {
            let millions = Double(tokens) / 1_000_000.0
            if abs(millions - millions.rounded()) < 0.05 {
                return "\(Int(millions.rounded()))M"
            }
            return String(format: "%.1fM", millions)
        }
        if tokens >= 1_000 {
            return "\(tokens / 1_000)k"
        }
        return "\(tokens)"
    }

    nonisolated static func tailLines(of content: String, maxLines: Int = 10) -> String {
        guard !content.isEmpty, maxLines > 0 else { return "" }
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count <= maxLines {
            return content
        }
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    static func severityTint(for rawSeverity: String) -> Color {
        switch rawSeverity.lowercased() {
        case "critical", "error", "high":
            return .red
        case "warning", "medium":
            return .orange
        case "low", "suggestion", "info":
            return .blue
        default:
            return .secondary
        }
    }

    nonisolated static func severityIcon(for rawSeverity: String) -> String {
        switch rawSeverity.lowercased() {
        case "critical", "error", "high":
            return "exclamationmark.octagon.fill"
        case "warning", "medium":
            return "exclamationmark.triangle.fill"
        case "low", "suggestion", "info":
            return "info.circle.fill"
        default:
            return "sparkle"
        }
    }

    static func adaptiveBadgeForeground(for tint: Color, colorScheme: ColorScheme) -> Color {
        if tint == .secondary {
            return colorScheme == .light ? Color.primary.opacity(0.74) : .secondary
        }
        if tint == .primary {
            return .primary
        }
        return colorScheme == .light
            ? tint.mix(with: .black, by: 0.32)
            : tint.mix(with: .white, by: 0.12)
    }

    nonisolated static func fileDisplayName(for path: String) -> String {
        let components = path.split(separator: "/")
        return components.last.map(String.init) ?? path
    }
}

// MARK: - Off-Main Decoded Image Cache & Views

final class LCAgentImageCache: @unchecked Sendable {
    static let shared = LCAgentImageCache()

    private let cache: NSCache<NSString, UIImage>

    private init() {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 48 * 1024 * 1024
        self.cache = cache
    }

    nonisolated static func cacheKey(for base64: String) -> String {
        let prefix = base64.prefix(32)
        let suffix = base64.suffix(24)
        return "\(base64.count):\(prefix):\(suffix)"
    }

    func cachedImage(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: UIImage, forKey key: String) {
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        let cost = max(1, Int(pixelWidth * pixelHeight * 4))
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    func decodeImage(base64: String, cacheKey: String) async -> UIImage? {
        if let existing = cachedImage(forKey: cacheKey) {
            return existing
        }
        let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
            guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
                  let image = UIImage(data: data) else {
                return nil
            }
            return image.preparingForDisplay() ?? image
        }.value

        if let decoded {
            store(decoded, forKey: cacheKey)
        }
        return decoded
    }
}

struct LCAgentImagePreviewItem: Identifiable {
    let id = UUID()
    let image: UIImage
    let caption: String?
}

// MARK: - Image Save, Copy & Share Helpers

@MainActor
enum LCAgentImageActions {
    enum SaveResult: Equatable, Sendable {
        case saved
        case denied(String)
        case failed(String)
    }

    static func saveToPhotos(_ image: UIImage) async -> SaveResult {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        switch status {
        case .authorized, .limited:
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAsset(from: image)
                }
                return .saved
            } catch {
                return .failed("Could not save to Photos: \(error.localizedDescription)")
            }
        case .denied, .restricted:
            return .denied("Photos access denied. Tap Share → Save to Files, or enable Photos access in Settings.")
        default:
            return .failed("Photos permission not granted. Tap Share → Save to Files instead.")
        }
    }

    static func copyImage(_ image: UIImage) {
        UIPasteboard.general.image = image
    }

    static func writeTempPNG(_ image: UIImage, suggestedName: String? = nil) async -> URL? {
        let baseName = LCAgentPNGExportHelper.sanitizeFilename(
            suggestedName ?? "studio-image",
            fallback: "studio-image",
            maxLength: 48
        )
        return await Task.detached(priority: .userInitiated) {
            let encodedData: Data?
            let ext: String
            if let png = image.pngData() {
                encodedData = png
                ext = "png"
            } else if let jpeg = image.jpegData(compressionQuality: 0.92) {
                encodedData = jpeg
                ext = "jpg"
            } else {
                return nil
            }
            guard let data = encodedData else { return nil }

            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("LCAgentImageShares", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            LCAgentPNGExportHelper.pruneStaleExports(in: directory, olderThan: 3600)

            let prefix = String(UUID().uuidString.prefix(8))
            let finalURL = directory.appendingPathComponent("\(prefix)-\(baseName).\(ext)")
            do {
                try data.write(to: finalURL, options: .atomic)
                return finalURL
            } catch {
                return nil
            }
        }.value
    }

    static func removeTempFile(at url: URL?) {
        LCAgentPNGExportHelper.removeTempFile(at: url)
    }
}

struct LCAgentCachedBase64ImageView: View {
    let base64: String
    var caption: String? = nil
    var contentMode: ContentMode = .fit
    var maxHeight: CGFloat = 220
    var cornerRadius: CGFloat = 14
    var showsExpandBadge: Bool = false
    var onTap: ((UIImage) -> Void)? = nil

    private struct QuickToast: Equatable {
        let message: String
        let isError: Bool
    }

    @State private var loadedImage: UIImage?
    @State private var didFailDecode = false
    @State private var shareItem: LCAgentPNGShareItem?
    @State private var activeShareURL: URL?
    @State private var quickToast: QuickToast?
    @State private var toastNonce = 0

    private var key: String {
        LCAgentImageCache.cacheKey(for: base64)
    }

    var body: some View {
        let displayImage = loadedImage ?? LCAgentImageCache.shared.cachedImage(forKey: key)

        Group {
            if let displayImage {
                let imageView = Image(uiImage: displayImage)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .frame(maxHeight: maxHeight)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                    }
                    .overlay(alignment: .topTrailing) {
                        if showsExpandBadge && onTap != nil {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(6)
                                .background {
                                    Circle()
                                        .fill(.black.opacity(0.45))
                                }
                                .glassEffect(.regular, in: .circle)
                                .padding(8)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if let toast = quickToast {
                            HStack(spacing: 5) {
                                Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(toast.isError ? Color.orange : Color.green)
                                Text(toast.message)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(2)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background {
                                Capsule()
                                    .fill(.black.opacity(0.72))
                            }
                            .padding(8)
                            .allowsHitTesting(false)
                            .transition(.opacity.combined(with: .scale(scale: 0.94)))
                        }
                    }

                if let onTap {
                    Button {
                        onTap(displayImage)
                    } label: {
                        imageView
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("View Fullscreen", systemImage: "arrow.up.left.and.arrow.down.right") {
                            onTap(displayImage)
                        }
                        Button("Save to Photos", systemImage: "square.and.arrow.down") {
                            Task {
                                let result = await LCAgentImageActions.saveToPhotos(displayImage)
                                switch result {
                                case .saved:
                                    presentToast("Saved to Photos", isError: false)
                                case .denied(let msg), .failed(let msg):
                                    presentToast(msg, isError: true)
                                }
                            }
                        }
                        Button("Copy Image", systemImage: "doc.on.doc") {
                            LCAgentImageActions.copyImage(displayImage)
                            presentToast("Copied", isError: false)
                        }
                        Button("Share", systemImage: "square.and.arrow.up") {
                            Task {
                                if let url = await LCAgentImageActions.writeTempPNG(displayImage, suggestedName: caption) {
                                    activeShareURL = url
                                    shareItem = LCAgentPNGShareItem(url: url)
                                } else {
                                    presentToast("Could not prepare image for sharing.", isError: true)
                                }
                            }
                        }
                    }
                    .accessibilityLabel(caption ?? "Attached image")
                    .accessibilityHint("Opens full-screen image preview.")
                } else {
                    imageView
                }
            } else if didFailDecode {
                HStack(spacing: 6) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .foregroundStyle(.secondary)
                    Text("Unable to preview image")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                }
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
                    .frame(width: min(maxHeight, 120), height: min(maxHeight, 90))
                    .overlay {
                        ProgressView()
                            .controlSize(.small)
                    }
            }
        }
        .sheet(item: $shareItem, onDismiss: {
            LCAgentImageActions.removeTempFile(at: activeShareURL)
            activeShareURL = nil
        }) { item in
            ActivityViewController(activityItems: [item.url])
                .presentationDetents([.medium, .large])
        }
        .task(id: toastNonce) {
            guard quickToast != nil else { return }
            let delay: Duration = (quickToast?.isError == true) ? .seconds(4.0) : .seconds(2.2)
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            quickToast = nil
        }
        .task(id: key) {
            if let cached = LCAgentImageCache.shared.cachedImage(forKey: key) {
                loadedImage = cached
                didFailDecode = false
                return
            }
            let decoded = await LCAgentImageCache.shared.decodeImage(base64: base64, cacheKey: key)
            if let decoded {
                loadedImage = decoded
                didFailDecode = false
            } else {
                didFailDecode = true
            }
        }
    }

    private func presentToast(_ message: String, isError: Bool) {
        quickToast = QuickToast(message: message, isError: isError)
        toastNonce &+= 1
    }
}

struct LCAgentImagePreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let item: LCAgentImagePreviewItem

    private struct StatusBanner: Equatable {
        let message: String
        let systemImage: String
        let isError: Bool
    }

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var isCaptionExpanded = false
    @State private var isSavingToPhotos = false
    @State private var didSaveToPhotos = false
    @State private var copiedTick = 0
    @State private var savedTick = 0
    @State private var statusBanner: StatusBanner?
    @State private var bannerNonce = 0
    @State private var shareItem: LCAgentPNGShareItem?
    @State private var activeShareURL: URL?

    private static let minScale: CGFloat = 1.0
    private static let maxScale: CGFloat = 5.0
    private static let doubleTapScale: CGFloat = 2.5

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let containerSize = proxy.size

                ZStack {
                    Color.black
                        .ignoresSafeArea()

                    Image(uiImage: item.image)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .offset(offset)
                        .frame(width: containerSize.width, height: containerSize.height)
                        .contentShape(Rectangle())
                        .gesture(magnifyGesture(containerSize: containerSize))
                        .gesture(panGesture(containerSize: containerSize), isEnabled: scale > 1.01)
                        .onTapGesture(count: 2) {
                            toggleDoubleTapZoom()
                        }
                        .accessibilityLabel(LCAgentDisplayHelpers.nonEmpty(item.caption) ?? "Full-screen image")
                        .accessibilityHint("Double tap to zoom in or out. Pinch to zoom.")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 8) {
                    if let statusBanner {
                        HStack(spacing: 8) {
                            Image(systemName: statusBanner.systemImage)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(statusBanner.isError ? Color.orange : Color.green)
                                .accessibilityHidden(true)

                            Text(statusBanner.message)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background {
                            Capsule()
                                .fill(.black.opacity(0.76))
                        }
                        .glassEffect(.regular, in: .capsule)
                        .padding(.horizontal, 16)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }

                    if let caption = LCAgentDisplayHelpers.nonEmpty(item.caption) {
                        Button {
                            if reduceMotion {
                                isCaptionExpanded.toggle()
                            } else {
                                withAnimation(.snappy(duration: 0.22)) {
                                    isCaptionExpanded.toggle()
                                }
                            }
                        } label: {
                            HStack(alignment: .top, spacing: 6) {
                                Text(caption)
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.92))
                                    .lineLimit(isCaptionExpanded ? nil : 2)
                                    .multilineTextAlignment(.leading)

                                Image(systemName: isCaptionExpanded ? "chevron.down" : "chevron.up")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.65))
                                    .padding(.top, 2)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(.black.opacity(0.62))
                            }
                            .overlay {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(.white.opacity(0.14), lineWidth: 0.6)
                            }
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 16)
                        .accessibilityLabel("Image caption: \(caption)")
                        .accessibilityHint(isCaptionExpanded ? "Collapses caption." : "Expands full caption.")
                    }
                }
                .padding(.bottom, 8)
            }
            .navigationTitle("Image Preview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                    }
                    .accessibilityLabel("Close")
                }

                if scale > 1.05 {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            resetZoom()
                        } label: {
                            Text(String(format: "%.1f×", scale))
                                .font(.caption.monospacedDigit().weight(.semibold))
                        }
                        .accessibilityLabel("Reset zoom from \(String(format: "%.1f", scale)) times")
                    }
                }

                ToolbarItemGroup(placement: .bottomBar) {
                    Button {
                        Task { await saveToPhotos() }
                    } label: {
                        if isSavingToPhotos {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Label(
                                didSaveToPhotos ? "Saved" : "Save",
                                systemImage: didSaveToPhotos ? "checkmark" : "square.and.arrow.down"
                            )
                        }
                    }
                    .disabled(isSavingToPhotos)
                    .sensoryFeedback(.success, trigger: savedTick)
                    .accessibilityLabel(didSaveToPhotos ? "Saved to Photos" : "Save to Photos")

                    Spacer()

                    Button {
                        LCAgentImageActions.copyImage(item.image)
                        copiedTick += 1
                        showBanner(message: "Copied to Clipboard", systemImage: "checkmark.circle.fill", isError: false)
                    } label: {
                        Label(
                            copiedTick > 0 ? "Copied" : "Copy",
                            systemImage: copiedTick > 0 ? "checkmark" : "doc.on.doc"
                        )
                    }
                    .sensoryFeedback(.success, trigger: copiedTick)
                    .accessibilityLabel(copiedTick > 0 ? "Copied Image" : "Copy Image")

                    Spacer()

                    Button {
                        Task { await shareImage() }
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Share Image")
                }
            }
            .sheet(item: $shareItem, onDismiss: {
                LCAgentImageActions.removeTempFile(at: activeShareURL)
                activeShareURL = nil
            }) { item in
                ActivityViewController(activityItems: [item.url])
                    .presentationDetents([.medium, .large])
            }
            .task(id: bannerNonce) {
                guard let current = statusBanner else { return }
                try? await Task.sleep(for: current.isError ? .seconds(4.5) : .seconds(2.6))
                guard !Task.isCancelled else { return }
                statusBanner = nil
            }
        }
        .preferredColorScheme(.dark)
    }

    private func magnifyGesture(containerSize: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let nextScale = min(Self.maxScale, max(Self.minScale, lastScale * value.magnification))
                scale = nextScale
                if nextScale <= 1.01 {
                    offset = .zero
                    lastOffset = .zero
                } else {
                    offset = clampedOffset(offset, in: containerSize, scale: nextScale)
                }
            }
            .onEnded { value in
                let finalScale = min(Self.maxScale, max(Self.minScale, lastScale * value.magnification))
                if finalScale <= 1.05 {
                    resetZoom()
                } else {
                    let clamped = clampedOffset(offset, in: containerSize, scale: finalScale)
                    if reduceMotion {
                        scale = finalScale
                        lastScale = finalScale
                        offset = clamped
                        lastOffset = clamped
                    } else {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.88)) {
                            scale = finalScale
                            lastScale = finalScale
                            offset = clamped
                            lastOffset = clamped
                        }
                    }
                }
            }
    }

    private func panGesture(containerSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                let proposed = CGSize(
                    width: lastOffset.width + value.translation.width,
                    height: lastOffset.height + value.translation.height
                )
                offset = clampedOffset(proposed, in: containerSize, scale: scale)
            }
            .onEnded { value in
                let proposed = CGSize(
                    width: lastOffset.width + value.translation.width,
                    height: lastOffset.height + value.translation.height
                )
                let clamped = clampedOffset(proposed, in: containerSize, scale: scale)
                offset = clamped
                lastOffset = clamped
            }
    }

    private func clampedOffset(_ proposed: CGSize, in containerSize: CGSize, scale: CGFloat) -> CGSize {
        guard scale > 1.01 else { return .zero }
        let maxX = max(0, (containerSize.width * (scale - 1.0)) / 2.0)
        let maxY = max(0, (containerSize.height * (scale - 1.0)) / 2.0)
        return CGSize(
            width: min(maxX, max(-maxX, proposed.width)),
            height: min(maxY, max(-maxY, proposed.height))
        )
    }

    private func toggleDoubleTapZoom() {
        let targetScale: CGFloat = scale > 1.05 ? Self.minScale : Self.doubleTapScale
        let apply = {
            scale = targetScale
            lastScale = targetScale
            offset = .zero
            lastOffset = .zero
        }
        if reduceMotion {
            apply()
        } else {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                apply()
            }
        }
    }

    private func resetZoom() {
        let apply = {
            scale = Self.minScale
            lastScale = Self.minScale
            offset = .zero
            lastOffset = .zero
        }
        if reduceMotion {
            apply()
        } else {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                apply()
            }
        }
    }

    private func saveToPhotos() async {
        guard !isSavingToPhotos else { return }
        isSavingToPhotos = true
        defer { isSavingToPhotos = false }

        let result = await LCAgentImageActions.saveToPhotos(item.image)
        switch result {
        case .saved:
            didSaveToPhotos = true
            savedTick += 1
            showBanner(message: "Saved to Photos", systemImage: "checkmark.circle.fill", isError: false)
        case .denied(let msg):
            showBanner(message: msg, systemImage: "exclamationmark.triangle.fill", isError: true)
        case .failed(let msg):
            showBanner(message: msg, systemImage: "exclamationmark.triangle.fill", isError: true)
        }
    }

    private func shareImage() async {
        guard let url = await LCAgentImageActions.writeTempPNG(item.image, suggestedName: item.caption) else {
            showBanner(message: "Could not export image for sharing.", systemImage: "exclamationmark.triangle.fill", isError: true)
            return
        }
        activeShareURL = url
        shareItem = LCAgentPNGShareItem(url: url)
    }

    private func showBanner(message: String, systemImage: String, isError: Bool) {
        statusBanner = StatusBanner(message: message, systemImage: systemImage, isError: isError)
        bannerNonce &+= 1
    }
}

// MARK: - Streaming-Safe Block-Level Markdown Renderer & Syntax Code Block Card

enum LCAgentMarkdownBlock: Identifiable, Equatable, Sendable {
    case heading(id: Int, level: Int, text: String)
    case paragraph(id: Int, text: String)
    case codeBlock(id: Int, language: String?, code: String, isClosed: Bool)
    case bulletItem(id: Int, indent: Int, text: String)
    case numberedItem(id: Int, number: String, indent: Int, text: String)
    case blockquote(id: Int, text: String)
    case table(id: Int, headers: [String], rows: [[String]])
    case thematicBreak(id: Int)

    var id: Int {
        switch self {
        case .heading(let id, _, _),
             .paragraph(let id, _),
             .codeBlock(let id, _, _, _),
             .bulletItem(let id, _, _),
             .numberedItem(let id, _, _, _),
             .blockquote(let id, _),
             .table(let id, _, _),
             .thematicBreak(let id):
            return id
        }
    }

    nonisolated func withID(_ newID: Int) -> LCAgentMarkdownBlock {
        switch self {
        case .heading(_, let level, let text):
            return .heading(id: newID, level: level, text: text)
        case .paragraph(_, let text):
            return .paragraph(id: newID, text: text)
        case .codeBlock(_, let language, let code, let isClosed):
            return .codeBlock(id: newID, language: language, code: code, isClosed: isClosed)
        case .bulletItem(_, let indent, let text):
            return .bulletItem(id: newID, indent: indent, text: text)
        case .numberedItem(_, let number, let indent, let text):
            return .numberedItem(id: newID, number: number, indent: indent, text: text)
        case .blockquote(_, let text):
            return .blockquote(id: newID, text: text)
        case .table(_, let headers, let rows):
            return .table(id: newID, headers: headers, rows: rows)
        case .thematicBreak:
            return .thematicBreak(id: newID)
        }
    }
}

enum LCAgentMarkdownParser {
    nonisolated static func parse(_ source: String) -> [LCAgentMarkdownBlock] {
        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var blocks: [LCAgentMarkdownBlock] = []
        var nextID = 0
        var index = 0

        func makeID() -> Int {
            defer { nextID += 1 }
            return nextID
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                index += 1
                continue
            }

            // 1. Fenced code block (handles unclosed trailing fence safely during streaming)
            if trimmed.hasPrefix("```") {
                let rawInfo = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                let firstToken = rawInfo.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
                let language = firstToken.isEmpty ? nil : firstToken
                index += 1
                var codeLines: [String] = []
                var isClosed = false
                while index < lines.count {
                    let candidate = lines[index]
                    if candidate.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        isClosed = true
                        index += 1
                        break
                    }
                    codeLines.append(candidate)
                    index += 1
                }
                blocks.append(
                    .codeBlock(
                        id: makeID(),
                        language: language,
                        code: codeLines.joined(separator: "\n"),
                        isClosed: isClosed
                    )
                )
                continue
            }

            // 2. Thematic break (---, ***, ___)
            if isThematicBreak(trimmed) {
                blocks.append(.thematicBreak(id: makeID()))
                index += 1
                continue
            }

            // 3. Heading (# .. ######)
            if let heading = parseHeading(trimmed) {
                blocks.append(.heading(id: makeID(), level: heading.level, text: heading.text))
                index += 1
                continue
            }

            // 4. Blockquote (> ...)
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    guard candidate.hasPrefix(">") else { break }
                    var stripped = String(candidate.dropFirst())
                    if stripped.hasPrefix(" ") {
                        stripped = String(stripped.dropFirst())
                    }
                    quoteLines.append(stripped)
                    index += 1
                }
                blocks.append(.blockquote(id: makeID(), text: quoteLines.joined(separator: "\n")))
                continue
            }

            // 5. Bullet list item (-, *, +)
            if let bullet = parseBullet(line) {
                blocks.append(.bulletItem(id: makeID(), indent: bullet.indent, text: bullet.text))
                index += 1
                continue
            }

            // 6. Numbered list item (1. ...)
            if let numbered = parseNumbered(line) {
                blocks.append(.numberedItem(id: makeID(), number: numbered.number, indent: numbered.indent, text: numbered.text))
                index += 1
                continue
            }

            // 7. GFM Pipe Table (header + separator + body rows, streaming-safe)
            if let table = parseTable(startingAt: index, in: lines) {
                blocks.append(.table(id: makeID(), headers: table.headers, rows: table.rows))
                index = table.nextIndex
                continue
            }

            // 8. Paragraph (coalesce contiguous plain lines)
            var paragraphLines: [String] = [line]
            index += 1
            while index < lines.count {
                let nextLine = lines[index]
                let nextTrimmed = nextLine.trimmingCharacters(in: .whitespaces)
                if nextTrimmed.isEmpty
                    || nextTrimmed.hasPrefix("```")
                    || nextTrimmed.hasPrefix(">")
                    || isThematicBreak(nextTrimmed)
                    || parseHeading(nextTrimmed) != nil
                    || parseBullet(nextLine) != nil
                    || parseNumbered(nextLine) != nil
                    || isTableStart(at: index, in: lines) {
                    break
                }
                paragraphLines.append(nextLine)
                index += 1
            }
            blocks.append(.paragraph(id: makeID(), text: paragraphLines.joined(separator: "\n")))
        }

        return blocks
    }

    private nonisolated static func isTableStart(at index: Int, in lines: [String]) -> Bool {
        guard index + 1 < lines.count else { return false }
        let headerLine = lines[index]
        let separatorLine = lines[index + 1]
        guard headerLine.contains("|") else { return false }
        let headers = parseTableCells(headerLine)
        guard !headers.isEmpty else { return false }
        return isTableSeparatorRow(separatorLine, expectedColumnCount: headers.count)
    }

    private nonisolated static func parseTable(
        startingAt startIndex: Int,
        in lines: [String]
    ) -> (headers: [String], rows: [[String]], nextIndex: Int)? {
        guard isTableStart(at: startIndex, in: lines) else { return nil }
        let headers = parseTableCells(lines[startIndex])
        let columnCount = headers.count
        guard columnCount > 0 else { return nil }

        var rows: [[String]] = []
        var cursor = startIndex + 2

        while cursor < lines.count {
            let candidate = lines[cursor]
            let trimmed = candidate.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty
                || trimmed.hasPrefix("```")
                || trimmed.hasPrefix(">")
                || isThematicBreak(trimmed)
                || parseHeading(trimmed) != nil
                || !trimmed.contains("|") {
                break
            }

            var cells = parseTableCells(candidate)
            if cells.count < columnCount {
                cells.append(contentsOf: Array(repeating: "", count: columnCount - cells.count))
            } else if cells.count > columnCount {
                cells = Array(cells.prefix(columnCount))
            }
            rows.append(cells)
            cursor += 1
        }

        return (headers: headers, rows: rows, nextIndex: cursor)
    }

    private nonisolated static func parseTableCells(_ line: String) -> [String] {
        var working = line.trimmingCharacters(in: .whitespaces)
        if working.hasPrefix("|") {
            working.removeFirst()
        }
        // Strip a single unescaped trailing pipe if present
        if working.hasSuffix("|") {
            var backslashCount = 0
            var scan = working.index(before: working.endIndex)
            while scan > working.startIndex {
                scan = working.index(before: scan)
                if working[scan] == "\\" {
                    backslashCount += 1
                } else {
                    break
                }
            }
            if backslashCount.isMultiple(of: 2) {
                working.removeLast()
            }
        }

        var cells: [String] = []
        var current = ""
        var escaped = false

        for ch in working {
            if escaped {
                if ch == "|" {
                    current.append("|")
                } else {
                    current.append("\\")
                    current.append(ch)
                }
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaped {
            current.append("\\")
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private nonisolated static func isTableSeparatorRow(_ line: String, expectedColumnCount: Int) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.contains("-") else { return false }
        if expectedColumnCount > 1 && !trimmed.contains("|") {
            return false
        }
        let cells = parseTableCells(trimmed)
        guard !cells.isEmpty else { return false }
        // Match exact column count normally; allow partially streamed trailing separator row
        guard cells.count == expectedColumnCount || (expectedColumnCount > 1 && cells.count < expectedColumnCount && cells.allSatisfy { isSeparatorCell($0, allowShort: true) }) else {
            return false
        }
        let allowShort = expectedColumnCount > 1
        return cells.allSatisfy { isSeparatorCell($0, allowShort: allowShort) }
    }

    private nonisolated static func isSeparatorCell(_ cell: String, allowShort: Bool) -> Bool {
        let trimmed = cell.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        var body = Substring(trimmed)
        if body.first == ":" {
            body = body.dropFirst()
        }
        if body.last == ":" {
            body = body.dropLast()
        }
        let minDashes = allowShort ? 1 : 3
        return body.count >= minDashes && body.allSatisfy { $0 == "-" }
    }

    private nonisolated static func isThematicBreak(_ trimmed: String) -> Bool {
        let stripped = trimmed.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3 else { return false }
        return stripped.allSatisfy { $0 == "-" }
            || stripped.allSatisfy { $0 == "*" }
            || stripped.allSatisfy { $0 == "_" }
    }

    private nonisolated static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        var hashes = 0
        for ch in trimmed {
            if ch == "#" {
                hashes += 1
            } else {
                break
            }
        }
        guard (1...6).contains(hashes) else { return nil }
        let rest = trimmed.dropFirst(hashes)
        guard rest.first == " " else { return nil }
        let title = rest.dropFirst().trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        return (hashes, title)
    }

    private nonisolated static func parseBullet(_ line: String) -> (indent: Int, text: String)? {
        let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" })
        let indent = leadingSpaces.reduce(into: 0) { count, ch in
            count += (ch == "\t" ? 2 : 1)
        } / 2
        let remainder = line.dropFirst(leadingSpaces.count)
        guard let marker = remainder.first, marker == "-" || marker == "*" || marker == "+" else {
            return nil
        }
        let afterMarker = remainder.dropFirst()
        guard afterMarker.first == " " else { return nil }
        let body = String(afterMarker.dropFirst()).trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return nil }
        return (min(indent, 3), body)
    }

    private nonisolated static func parseNumbered(_ line: String) -> (number: String, indent: Int, text: String)? {
        let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" })
        let indent = leadingSpaces.reduce(into: 0) { count, ch in
            count += (ch == "\t" ? 2 : 1)
        } / 2
        let remainder = line.dropFirst(leadingSpaces.count)
        let digits = remainder.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty, digits.count <= 4 else { return nil }
        let afterDigits = remainder.dropFirst(digits.count)
        guard afterDigits.first == "." || afterDigits.first == ")" else { return nil }
        let afterPunct = afterDigits.dropFirst()
        guard afterPunct.first == " " else { return nil }
        let body = String(afterPunct.dropFirst()).trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return nil }
        return (String(digits), min(indent, 3), body)
    }
}

enum LCAgentCodeSyntaxHighlighter {
    private static let keywords: Set<String> = [
        // Swift / ObjC / C
        "actor", "any", "as", "async", "await", "break", "case", "catch", "class",
        "continue", "default", "defer", "do", "else", "enum", "extension", "fallthrough",
        "false", "fileprivate", "final", "for", "func", "guard", "if", "import", "in",
        "init", "inout", "internal", "is", "let", "mutating", "nil", "nonisolated",
        "open", "operator", "override", "private", "protocol", "public", "repeat",
        "rethrows", "return", "self", "Self", "some", "static", "struct", "subscript",
        "super", "switch", "throw", "throws", "true", "try", "typealias", "var", "weak",
        "where", "while", "void", "const", "int", "bool", "char", "uint8_t", "size_t",
        "typedef", "sizeof", "NULL", "YES", "NO", "id", "instancetype",
        // Python / JS / TS / Shell
        "def", "lambda", "from", "with", "yield", "pass", "raise", "None", "True", "False",
        "function", "export", "interface", "type", "new", "typeof", "null", "undefined",
        "fi", "then", "elif", "esac", "done", "local", "echo"
    ]

    nonisolated static func highlight(_ code: String, language: String?) -> AttributedString {
        // Keep scrolling smooth on huge dumps by falling back to plain monospaced text.
        guard code.count <= 24_000 else {
            return AttributedString(code)
        }

        let lowerLang = (language ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hashComments = ["py", "python", "sh", "bash", "zsh", "shell", "yaml", "yml", "toml", "ruby", "rb", "makefile"].contains(lowerLang)
        let jsonMode = ["json", "jsonc", "chart", "charts", "ui", "json-ui", "jsonui"].contains(lowerLang)
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false)
        var result = AttributedString()
        var inBlockComment = false

        for (lineIndex, rawLine) in lines.enumerated() {
            if lineIndex > 0 {
                result.append(AttributedString("\n"))
            }
            let line = String(rawLine)
            result.append(highlightLine(
                line,
                hashComments: hashComments,
                jsonMode: jsonMode,
                inBlockComment: &inBlockComment
            ))
        }
        return result
    }

    private nonisolated static func highlightLine(
        _ line: String,
        hashComments: Bool,
        jsonMode: Bool,
        inBlockComment: inout Bool
    ) -> AttributedString {
        var output = AttributedString()
        var idx = line.startIndex

        while idx < line.endIndex {
            // Continue an open /* ... */ block comment across lines.
            if inBlockComment {
                if let endRange = line.range(of: "*/", range: idx..<line.endIndex) {
                    var comment = AttributedString(String(line[idx..<endRange.upperBound]))
                    comment[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.secondary
                    output.append(comment)
                    idx = endRange.upperBound
                    inBlockComment = false
                    continue
                } else {
                    var comment = AttributedString(String(line[idx...]))
                    comment[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.secondary
                    output.append(comment)
                    break
                }
            }

            let ch = line[idx]

            // Line comments (// ...) and block comments (/* ... */)
            if ch == "/" {
                let next = line.index(after: idx)
                if next < line.endIndex && line[next] == "/" {
                    var comment = AttributedString(String(line[idx...]))
                    comment[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.secondary
                    output.append(comment)
                    break
                }
                if next < line.endIndex && line[next] == "*" {
                    let searchStart = line.index(after: next)
                    if searchStart < line.endIndex,
                       let endRange = line.range(of: "*/", range: searchStart..<line.endIndex) {
                        var comment = AttributedString(String(line[idx..<endRange.upperBound]))
                        comment[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.secondary
                        output.append(comment)
                        idx = endRange.upperBound
                        continue
                    } else {
                        var comment = AttributedString(String(line[idx...]))
                        comment[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.secondary
                        output.append(comment)
                        inBlockComment = true
                        break
                    }
                }
            }
            if hashComments && ch == "#" {
                var comment = AttributedString(String(line[idx...]))
                comment[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.secondary
                output.append(comment)
                break
            }

            // Double-quoted & single-quoted strings (plus JSON property key detection)
            if ch == "\"" || ch == "'" {
                let quoteChar = ch
                var cursor = line.index(after: idx)
                var escaped = false
                while cursor < line.endIndex {
                    let cur = line[cursor]
                    cursor = line.index(after: cursor)
                    if escaped {
                        escaped = false
                    } else if cur == "\\" {
                        escaped = true
                    } else if cur == quoteChar {
                        break
                    }
                }

                var isJSONKey = false
                if quoteChar == "\"" && jsonMode {
                    var lookahead = cursor
                    while lookahead < line.endIndex && (line[lookahead] == " " || line[lookahead] == "\t") {
                        lookahead = line.index(after: lookahead)
                    }
                    if lookahead < line.endIndex && line[lookahead] == ":" {
                        isJSONKey = true
                    }
                }

                var literal = AttributedString(String(line[idx..<cursor]))
                literal[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = isJSONKey ? Color.teal : Color.red
                output.append(literal)
                idx = cursor
                continue
            }

            // Attributes / preprocessor directives (@MainActor, @State, #if)
            if ch == "@" || (!hashComments && ch == "#") {
                var cursor = line.index(after: idx)
                while cursor < line.endIndex && (line[cursor].isLetter || line[cursor].isNumber || line[cursor] == "_") {
                    cursor = line.index(after: cursor)
                }
                if cursor > line.index(after: idx) {
                    var token = AttributedString(String(line[idx..<cursor]))
                    token[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.indigo
                    output.append(token)
                    idx = cursor
                    continue
                }
            }

            // Identifiers & keywords
            if ch.isLetter || ch == "_" {
                var cursor = line.index(after: idx)
                while cursor < line.endIndex && (line[cursor].isLetter || line[cursor].isNumber || line[cursor] == "_") {
                    cursor = line.index(after: cursor)
                }
                let word = String(line[idx..<cursor])
                var token = AttributedString(word)
                if keywords.contains(word) {
                    token[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.purple
                } else if let first = word.first, first.isUppercase, word.count > 1 {
                    token[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.teal
                }
                output.append(token)
                idx = cursor
                continue
            }

            // Numeric literals
            if ch.isASCII && ch.isNumber {
                var cursor = line.index(after: idx)
                while cursor < line.endIndex {
                    let c = line[cursor]
                    if c.isNumber || c == "." || c == "_" || c == "x" || c == "X" || ("a"..."f").contains(c) || ("A"..."F").contains(c) {
                        cursor = line.index(after: cursor)
                    } else {
                        break
                    }
                }
                var number = AttributedString(String(line[idx..<cursor]))
                number[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.blue
                output.append(number)
                idx = cursor
                continue
            }

            // Plain punctuation / whitespace run
            var cursor = line.index(after: idx)
            while cursor < line.endIndex {
                let c = line[cursor]
                if c == "/" || c == "\"" || c == "'" || c == "@" || c == "#" || c.isLetter || c == "_" || (c.isASCII && c.isNumber) {
                    break
                }
                cursor = line.index(after: cursor)
            }
            output.append(AttributedString(String(line[idx..<cursor])))
            idx = cursor
        }

        return output
    }
}

struct LCAgentCodeBlockView: View {
    let language: String?
    let code: String
    let isClosed: Bool

    @State private var copyTick = 0
    @State private var showCopied = false
    @State private var showLineNumbers = false
    @State private var highlightedCode: AttributedString? = nil
    @State private var highlightedSource: String = ""

    private var languageTitle: String {
        if let language = LCAgentDisplayHelpers.nonEmpty(language) {
            return language.uppercased()
        }
        return "CODE"
    }

    private var lineCount: Int {
        code.isEmpty ? 0 : code.split(separator: "\n", omittingEmptySubsequences: false).count
    }

    private var highlightTaskID: String {
        "\(language ?? "")|\(code.count)|\(isClosed)"
    }

    var body: some View {
        let totalLines = lineCount

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(languageTitle)
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.primary.opacity(0.82))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background {
                    Capsule()
                        .fill(Color.primary.opacity(0.06))
                }
                .padding(.leading, 10)

                if totalLines > 0 {
                    Text("\(totalLines) \(totalLines == 1 ? "line" : "lines")")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background {
                            Capsule()
                                .fill(Color.primary.opacity(0.04))
                        }
                }

                if !isClosed {
                    ProgressView()
                        .controlSize(.mini)
                }

                Spacer(minLength: 6)

                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        showLineNumbers.toggle()
                    }
                } label: {
                    Image(systemName: "list.number")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(showLineNumbers ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                        .frame(minWidth: 36, minHeight: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showLineNumbers ? "Hide line numbers" : "Show line numbers")

                Button {
                    UIPasteboard.general.string = code
                    copyTick += 1
                    showCopied = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: showCopied ? "checkmark" : "doc.on.doc")
                            .font(.caption.weight(.semibold))
                        Text(showCopied ? "Copied" : "Copy")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(showCopied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                    .padding(.horizontal, 10)
                    .frame(minWidth: 44, minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.success, trigger: copyTick)
                .accessibilityLabel(showCopied ? "Code copied" : "Copy \(languageTitle) code")
            }
            .background {
                Color.primary.opacity(0.04)
            }

            Divider()

            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 0) {
                    if showLineNumbers && totalLines > 0 {
                        let gutterText = (1...totalLines).map(String.init).joined(separator: "\n")
                        Text(gutterText)
                            .font(.footnote.monospaced().monospacedDigit())
                            .foregroundStyle(.secondary.opacity(0.65))
                            .multilineTextAlignment(.trailing)
                            .padding(.vertical, 12)
                            .padding(.leading, 10)
                            .padding(.trailing, 8)
                            .background {
                                Color.primary.opacity(0.03)
                            }
                            .accessibilityHidden(true)

                        Divider()
                    }

                    Group {
                        if let highlightedCode, highlightedSource == code {
                            Text(highlightedCode)
                        } else {
                            Text(code)
                        }
                    }
                    .font(.footnote.monospaced())
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
            }
            .scrollIndicators(.visible)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(uiColor: .tertiarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
        }
        .task(id: highlightTaskID) {
            let snapshotCode = code
            let snapshotLanguage = language
            if highlightedSource == snapshotCode && highlightedCode != nil {
                return
            }
            if !isClosed {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
            }
            let rendered = await Task.detached(priority: .userInitiated) {
                LCAgentCodeSyntaxHighlighter.highlight(snapshotCode, language: snapshotLanguage)
            }.value
            guard !Task.isCancelled else { return }
            highlightedCode = rendered
            highlightedSource = snapshotCode
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            showCopied = false
        }
    }
}

private struct LCAgentMarkdownTableView: View {
    let headers: [String]
    let rows: [[String]]

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { colIndex, header in
                        LCAgentMarkdownView.inlineMarkdownText(header.isEmpty ? " " : header)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .frame(minWidth: 64, maxWidth: 260, alignment: .leading)
                            .overlay(alignment: .leading) {
                                if colIndex > 0 {
                                    Rectangle()
                                        .fill(Color.primary.opacity(0.10))
                                        .frame(width: 0.5)
                                }
                            }
                    }
                }
                .background {
                    Color.accentColor.opacity(colorScheme == .light ? 0.10 : 0.18)
                }

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                    Divider()
                        .gridCellUnsizedAxes(.horizontal)

                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { colIndex, cell in
                            LCAgentMarkdownView.inlineMarkdownText(cell.isEmpty ? " " : cell)
                                .font(.footnote)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .frame(minWidth: 64, maxWidth: 260, alignment: .leading)
                                .overlay(alignment: .leading) {
                                    if colIndex > 0 {
                                        Rectangle()
                                            .fill(Color.primary.opacity(0.08))
                                            .frame(width: 0.5)
                                    }
                                }
                        }
                    }
                    .background {
                        rowIndex.isMultiple(of: 2)
                            ? Color.clear
                            : Color.primary.opacity(colorScheme == .light ? 0.035 : 0.05)
                    }
                }
            }
        }
        .scrollIndicators(.visible)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(uiColor: .tertiarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
        }
    }
}

@MainActor
enum LCAgentMarkdownRenderCache {
    private final class BlocksBox: NSObject {
        let blocks: [LCAgentMarkdownBlock]
        init(_ blocks: [LCAgentMarkdownBlock]) {
            self.blocks = blocks
        }
    }

    private final class AttributedBox: NSObject {
        let value: AttributedString
        init(_ value: AttributedString) {
            self.value = value
        }
    }

    private static let fullMessageCache: NSCache<NSString, BlocksBox> = {
        let cache = NSCache<NSString, BlocksBox>()
        cache.countLimit = 128
        cache.totalCostLimit = 6 * 1024 * 1024
        return cache
    }()

    private static let chunkCache: NSCache<NSString, BlocksBox> = {
        let cache = NSCache<NSString, BlocksBox>()
        cache.countLimit = 512
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    private static let inlineCache: NSCache<NSString, AttributedBox> = {
        let cache = NSCache<NSString, AttributedBox>()
        cache.countLimit = 1024
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    // Fast-path incremental prefix memo for monotonic streaming text updates.
    private static var lastStreamingPrefixText: String = ""
    private static var lastStreamingPrefixBlocks: [LCAgentMarkdownBlock] = []

    static func parseBlocks(_ raw: String) -> [LCAgentMarkdownBlock] {
        guard !raw.isEmpty else { return [] }

        let fullKey = raw as NSString
        if let cached = fullMessageCache.object(forKey: fullKey) {
            return cached.blocks
        }

        let normalized: String
        if raw.contains("\r") {
            normalized = raw
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        } else {
            normalized = raw
        }

        var prefixBlocks: [LCAgentMarkdownBlock]
        let tailText: String

        if !lastStreamingPrefixText.isEmpty && normalized.hasPrefix(lastStreamingPrefixText) {
            let suffix = String(normalized.dropFirst(lastStreamingPrefixText.count))
            let split = splitCompletedPrefixAndTail(suffix)
            prefixBlocks = lastStreamingPrefixBlocks
            if !split.completedChunks.isEmpty {
                var nextID = prefixBlocks.count
                for chunk in split.completedChunks {
                    let parsed = cachedChunkBlocks(chunk)
                    for block in parsed {
                        prefixBlocks.append(block.withID(nextID))
                        nextID += 1
                    }
                }
                lastStreamingPrefixText += split.completedPrefix
                lastStreamingPrefixBlocks = prefixBlocks
            } else if !split.completedPrefix.isEmpty {
                lastStreamingPrefixText += split.completedPrefix
            }
            tailText = split.tail
        } else {
            let split = splitCompletedPrefixAndTail(normalized)
            prefixBlocks = []
            var nextID = 0
            for chunk in split.completedChunks {
                let parsed = cachedChunkBlocks(chunk)
                for block in parsed {
                    prefixBlocks.append(block.withID(nextID))
                    nextID += 1
                }
            }
            if !split.completedPrefix.isEmpty {
                lastStreamingPrefixText = split.completedPrefix
                lastStreamingPrefixBlocks = prefixBlocks
            }
            tailText = split.tail
        }

        var result = prefixBlocks
        if !tailText.isEmpty {
            let tailBlocks = cachedChunkBlocks(tailText, storeInCache: false)
            var nextID = result.count
            result.reserveCapacity(result.count + tailBlocks.count)
            for block in tailBlocks {
                result.append(block.withID(nextID))
                nextID += 1
            }
        }

        if raw.utf8.count <= 256_000 {
            fullMessageCache.setObject(BlocksBox(result), forKey: fullKey, cost: raw.utf8.count)
        }
        return result
    }

    static func inlineAttributedString(_ raw: String) -> AttributedString? {
        let key = raw as NSString
        if let cached = inlineCache.object(forKey: key) {
            return cached.value
        }
        guard let parsed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else {
            return nil
        }
        if raw.utf8.count <= 32_768 {
            inlineCache.setObject(AttributedBox(parsed), forKey: key, cost: raw.utf8.count)
        }
        return parsed
    }

    private static func cachedChunkBlocks(_ chunk: String, storeInCache: Bool = true) -> [LCAgentMarkdownBlock] {
        let key = chunk as NSString
        if let cached = chunkCache.object(forKey: key) {
            return cached.blocks
        }
        let parsed = LCAgentMarkdownParser.parse(chunk)
        if storeInCache && chunk.utf8.count <= 65_536 {
            chunkCache.setObject(BlocksBox(parsed), forKey: key, cost: chunk.utf8.count)
        }
        return parsed
    }

    /// Splits normalized markdown on newline-terminated blank lines strictly outside
    /// fenced code blocks so completed prefix chunks are independent and cacheable.
    private static func splitCompletedPrefixAndTail(
        _ normalized: String
    ) -> (completedPrefix: String, completedChunks: [String], tail: String) {
        var inCodeFence = false
        var completedChunks: [String] = []
        var chunkStart: String.Index? = nil
        var completedPrefixEnd = normalized.startIndex
        var cursor = normalized.startIndex

        while cursor < normalized.endIndex {
            let lineStart = cursor
            let newlineIndex = normalized[cursor...].firstIndex(of: "\n")
            let lineEnd = newlineIndex ?? normalized.endIndex
            let hasNewline = newlineIndex != nil
            let nextCursor = hasNewline ? normalized.index(after: lineEnd) : normalized.endIndex

            let trimmed = normalized[lineStart..<lineEnd].trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                if chunkStart == nil {
                    chunkStart = lineStart
                }
                inCodeFence.toggle()
            } else if !inCodeFence && hasNewline && trimmed.isEmpty {
                if let start = chunkStart {
                    completedChunks.append(String(normalized[start..<lineStart]))
                    chunkStart = nil
                }
                completedPrefixEnd = nextCursor
            } else if !trimmed.isEmpty {
                if chunkStart == nil {
                    chunkStart = lineStart
                }
            }

            cursor = nextCursor
        }

        let completedPrefix = completedPrefixEnd > normalized.startIndex
            ? String(normalized[..<completedPrefixEnd])
            : ""
        let tail = completedPrefixEnd < normalized.endIndex
            ? String(normalized[completedPrefixEnd...])
            : ""
        return (completedPrefix, completedChunks, tail)
    }
}

struct LCAgentMarkdownView: View {
    let text: String

    var body: some View {
        let blocks = LCAgentMarkdownRenderCache.parseBlocks(text)

        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks) { block in
                switch block {
                case .heading(_, let level, let headingText):
                    Self.inlineMarkdownText(headingText)
                        .font(headingFont(for: level))
                        .foregroundStyle(.primary)
                        .padding(.top, level <= 2 ? 4 : 2)
                case .paragraph(_, let bodyText):
                    Self.inlineMarkdownText(bodyText)
                        .font(.body)
                        .foregroundStyle(.primary)
                case .codeBlock(_, let language, let code, let isClosed):
                    codeBlockView(language: language, code: code, isClosed: isClosed)
                case .bulletItem(_, let indent, let itemText):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Self.inlineMarkdownText(itemText)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, CGFloat(indent) * 14)
                case .numberedItem(_, let number, let indent, let itemText):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(number).")
                            .font(.callout.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                        Self.inlineMarkdownText(itemText)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, CGFloat(indent) * 14)
                case .blockquote(_, let quoteText):
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(Color.accentColor.opacity(0.65))
                            .frame(width: 3)
                        Self.inlineMarkdownText(quoteText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 2)
                case .table(_, let headers, let rows):
                    LCAgentMarkdownTableView(headers: headers, rows: rows)
                case .thematicBreak:
                    Divider()
                        .padding(.vertical, 4)
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1:
            return .title3.weight(.bold)
        case 2:
            return .headline.weight(.semibold)
        default:
            return .subheadline.weight(.semibold)
        }
    }

    @ViewBuilder
    private func codeBlockView(language: String?, code: String, isClosed: Bool) -> some View {
        let normalized = (language ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        switch normalized {
        case "chart", "charts":
            LCAgentChartBlockView(rawJSON: code, isClosed: isClosed)
        case "ui", "json-ui", "jsonui":
            LCAgentGenerativeUIBlockView(rawJSON: code, isClosed: isClosed)
        case "svg":
            LCAgentSVGBlockView(svgSource: code, isClosed: isClosed)
        case "html", "htm", "xhtml":
            LCAgentHTMLBlockView(source: code, language: normalized, isClosed: isClosed, defaultToPreview: true)
        case "js", "javascript":
            LCAgentHTMLBlockView(
                source: code,
                language: normalized,
                isClosed: isClosed,
                defaultToPreview: LCAgentHTMLBlockView.shouldDefaultJSPreview(code)
            )
        case "diff", "patch":
            LCAgentRichDiffView(unifiedDiff: code, isClosed: isClosed)
        case "json", "jsonc", "":
            if isClosed && LCAgentChartSpec.canAutoPromoteJSON(code) {
                LCAgentChartBlockView(rawJSON: code, isClosed: isClosed)
            } else if isClosed && LCAgentGenerativeUISpec.canAutoPromoteJSON(code) {
                LCAgentGenerativeUIBlockView(rawJSON: code, isClosed: isClosed)
            } else {
                LCAgentCodeBlockView(language: language, code: code, isClosed: isClosed)
            }
        default:
            LCAgentCodeBlockView(language: language, code: code, isClosed: isClosed)
        }
    }

    fileprivate static func inlineMarkdownText(_ raw: String) -> Text {
        if let parsed = LCAgentMarkdownRenderCache.inlineAttributedString(raw) {
            return Text(parsed)
        }
        return Text(raw)
    }
}

// MARK: - Badge Pill

struct LCAgentBadgePill: View {
    @Environment(\.colorScheme) private var colorScheme

    let label: String
    let systemImage: String?
    let tint: Color

    init(_ label: String, systemImage: String? = nil, tint: Color) {
        self.label = label
        self.systemImage = systemImage
        self.tint = tint
    }

    var body: some View {
        let foreground = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: tint, colorScheme: colorScheme)

        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            Text(label)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background {
            Capsule()
                .fill(tint.opacity(colorScheme == .light ? 0.14 : 0.20))
        }
    }
}

// MARK: - Model Modality Filter & Capability Icons

enum LCAgentModelModalityFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case vision
    case audioVideo
    case thinking
    case imageGen
    case textOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:
            return "All"
        case .vision:
            return "Vision"
        case .audioVideo:
            return "Audio/Video"
        case .thinking:
            return "Thinking"
        case .imageGen:
            return "Image Gen"
        case .textOnly:
            return "Text Only"
        }
    }

    var systemImage: String? {
        switch self {
        case .all:
            return nil
        case .vision:
            return "photo"
        case .audioVideo:
            return "waveform"
        case .thinking:
            return "brain"
        case .imageGen:
            return "photo.badge.plus"
        case .textOnly:
            return "textformat"
        }
    }

    var tint: Color {
        switch self {
        case .all:
            return .accentColor
        case .vision:
            return .blue
        case .audioVideo:
            return .teal
        case .thinking:
            return .purple
        case .imageGen:
            return .pink
        case .textOnly:
            return .secondary
        }
    }

    func matches(_ model: LCAgentModelOption) -> Bool {
        switch self {
        case .all:
            return true
        case .vision:
            return model.supportsVision
        case .audioVideo:
            return model.supportsAudio || model.supportsVideo
        case .thinking:
            return model.supportsThinking
        case .imageGen:
            return model.supportsImageGeneration
        case .textOnly:
            return model.isTextOnly
        }
    }
}

struct LCAgentModelModalityFilterBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var selectedFilter: LCAgentModelModalityFilter
    let models: [LCAgentModelOption]

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(LCAgentModelModalityFilter.allCases) { filter in
                    let isSelected = filter == selectedFilter
                    let matchCount = models.reduce(into: 0) { count, model in
                        if filter.matches(model) { count += 1 }
                    }
                    let activeTint = filter == .textOnly ? Color.accentColor : filter.tint
                    let foreground: Color = isSelected
                        ? LCAgentDisplayHelpers.adaptiveBadgeForeground(for: activeTint, colorScheme: colorScheme)
                        : .primary

                    Button {
                        selectedFilter = filter
                    } label: {
                        HStack(spacing: 5) {
                            if let systemImage = filter.systemImage {
                                Image(systemName: systemImage)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(isSelected ? foreground : LCAgentDisplayHelpers.adaptiveBadgeForeground(for: filter.tint, colorScheme: colorScheme))
                                    .accessibilityHidden(true)
                            }
                            Text(filter.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(foreground)
                                .lineLimit(1)

                            if filter != .all && matchCount > 0 {
                                Text("\(matchCount)")
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(minHeight: 34)
                        .background {
                            Capsule()
                                .fill(
                                    isSelected
                                        ? activeTint.opacity(colorScheme == .light ? 0.16 : 0.24)
                                        : Color(uiColor: .secondarySystemGroupedBackground)
                                )
                        }
                        .overlay {
                            Capsule()
                                .strokeBorder(
                                    isSelected ? activeTint.opacity(0.45) : Color.primary.opacity(0.08),
                                    lineWidth: 0.8
                                )
                        }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(filter.title), \(matchCount) models")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .scrollIndicators(.hidden)
    }
}

struct LCAgentModelModalityIconsRow: View {
    @Environment(\.colorScheme) private var colorScheme

    let contextWindow: Int
    let supportsText: Bool
    let supportsVision: Bool
    let supportsAudio: Bool
    let supportsVideo: Bool
    let supportsDocuments: Bool
    let supportsThinking: Bool
    let supportsImageGeneration: Bool
    let supportsTools: Bool
    let isTextOnly: Bool

    init(model: LCAgentModelOption) {
        self.contextWindow = model.contextWindow
        self.supportsText = model.supportsText
        self.supportsVision = model.supportsVision
        self.supportsAudio = model.supportsAudio
        self.supportsVideo = model.supportsVideo
        self.supportsDocuments = model.supportsDocuments
        self.supportsThinking = model.supportsThinking
        self.supportsImageGeneration = model.supportsImageGeneration
        self.supportsTools = model.supportsTools
        self.isTextOnly = model.isTextOnly
    }

    init(
        contextWindow: Int,
        supportsText: Bool = true,
        supportsVision: Bool = false,
        supportsAudio: Bool = false,
        supportsVideo: Bool = false,
        supportsDocuments: Bool = false,
        supportsThinking: Bool = false,
        supportsImageGeneration: Bool = false,
        supportsTools: Bool = true,
        isTextOnly: Bool? = nil
    ) {
        self.contextWindow = contextWindow
        self.supportsText = supportsText
        self.supportsVision = supportsVision
        self.supportsAudio = supportsAudio
        self.supportsVideo = supportsVideo
        self.supportsDocuments = supportsDocuments
        self.supportsThinking = supportsThinking
        self.supportsImageGeneration = supportsImageGeneration
        self.supportsTools = supportsTools
        self.isTextOnly = isTextOnly ?? (
            !supportsVision
            && !supportsAudio
            && !supportsVideo
            && !supportsImageGeneration
        )
    }

    @ViewBuilder
    private var contextBadge: some View {
        if contextWindow > 0 {
            let formatted = LCAgentDisplayHelpers.formatContextWindow(contextWindow)
            LCAgentBadgePill("\(formatted) ctx", tint: .secondary)
                .accessibilityLabel("\(formatted) token context window")
        }
    }

    @ViewBuilder
    private var modalityBadges: some View {
        if supportsText {
            if isTextOnly {
                textOnlyPill
            } else {
                textIconBadge
            }
        }
        if supportsVision {
            iconBadge(systemImage: "photo", tint: .blue, accessibilityLabel: "Supports vision and image input")
        }
        if supportsAudio {
            iconBadge(systemImage: "waveform", tint: .teal, accessibilityLabel: "Supports audio input")
        }
        if supportsVideo {
            iconBadge(systemImage: "film", tint: .indigo, accessibilityLabel: "Supports video input")
        }
        if supportsDocuments {
            iconBadge(systemImage: "doc.text", tint: .orange, accessibilityLabel: "Supports documents and PDF input")
        }
        if supportsThinking {
            iconBadge(systemImage: "brain", tint: .purple, accessibilityLabel: "Supports thinking and reasoning")
        }
        if supportsImageGeneration {
            iconBadge(systemImage: "photo.badge.plus", tint: .pink, accessibilityLabel: "Supports image generation")
        }
    }

    @ViewBuilder
    private var noToolsBadge: some View {
        if !supportsTools {
            LCAgentBadgePill("No Tools", systemImage: "slash.circle", tint: .orange)
                .accessibilityLabel("Does not support tool calling")
        }
    }

    private var textIconBadge: some View {
        let foreground = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .secondary, colorScheme: colorScheme)
        return Text("T")
            .font(.caption2.monospaced().weight(.bold))
            .foregroundStyle(foreground)
            .frame(minWidth: 20, minHeight: 20)
            .padding(.horizontal, 3)
            .background {
                Capsule()
                    .fill(Color.secondary.opacity(colorScheme == .light ? 0.14 : 0.22))
            }
            .overlay {
                Capsule()
                    .strokeBorder(Color.secondary.opacity(colorScheme == .light ? 0.16 : 0.24), lineWidth: 0.5)
            }
            .accessibilityLabel("Supports text input")
    }

    private var textOnlyPill: some View {
        let foreground = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .secondary, colorScheme: colorScheme)
        return HStack(spacing: 3) {
            Text("T")
                .font(.caption2.monospaced().weight(.bold))
            Text("· Text")
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .frame(minHeight: 20)
        .background {
            Capsule()
                .fill(Color.secondary.opacity(colorScheme == .light ? 0.14 : 0.22))
        }
        .overlay {
            Capsule()
                .strokeBorder(Color.secondary.opacity(colorScheme == .light ? 0.16 : 0.24), lineWidth: 0.5)
        }
        .accessibilityLabel("Text only model")
    }

    private func iconBadge(systemImage: String, tint: Color, accessibilityLabel: String) -> some View {
        let foreground = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: tint, colorScheme: colorScheme)
        return Image(systemName: systemImage)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(foreground)
            .frame(minWidth: 20, minHeight: 20)
            .padding(.horizontal, 4)
            .background {
                Capsule()
                    .fill(tint.opacity(colorScheme == .light ? 0.14 : 0.22))
            }
            .overlay {
                Capsule()
                    .strokeBorder(tint.opacity(colorScheme == .light ? 0.18 : 0.28), lineWidth: 0.5)
            }
            .accessibilityLabel(accessibilityLabel)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) {
                contextBadge
                modalityBadges
                noToolsBadge
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    modalityBadges
                }
                HStack(spacing: 5) {
                    contextBadge
                    noToolsBadge
                }
            }
        }
    }
}

// MARK: - Shared Model Picker Row

struct LCAgentModelPickerRow: View {
    let displayName: String
    let modelID: String
    let contextWindow: Int
    let supportsText: Bool
    let supportsVision: Bool
    let supportsAudio: Bool
    let supportsVideo: Bool
    let supportsDocuments: Bool
    let supportsThinking: Bool
    let supportsImageGeneration: Bool
    let supportsTools: Bool
    let isTextOnly: Bool
    let isSelected: Bool
    let onSelect: () -> Void

    init(
        displayName: String,
        modelID: String,
        contextWindow: Int,
        supportsThinking: Bool,
        supportsVision: Bool,
        isSelected: Bool,
        onSelect: @escaping () -> Void
    ) {
        self.displayName = displayName
        self.modelID = modelID
        self.contextWindow = contextWindow
        self.supportsText = true
        self.supportsVision = supportsVision
        self.supportsAudio = false
        self.supportsVideo = false
        self.supportsDocuments = false
        self.supportsThinking = supportsThinking
        self.supportsImageGeneration = false
        self.supportsTools = true
        self.isTextOnly = !supportsVision
        self.isSelected = isSelected
        self.onSelect = onSelect
    }

    init(
        model: LCAgentModelOption,
        isSelected: Bool,
        onSelect: @escaping () -> Void
    ) {
        self.displayName = model.displayName
        self.modelID = model.id
        self.contextWindow = model.contextWindow
        self.supportsText = model.supportsText
        self.supportsVision = model.supportsVision
        self.supportsAudio = model.supportsAudio
        self.supportsVideo = model.supportsVideo
        self.supportsDocuments = model.supportsDocuments
        self.supportsThinking = model.supportsThinking
        self.supportsImageGeneration = model.supportsImageGeneration
        self.supportsTools = model.supportsTools
        self.isTextOnly = model.isTextOnly
        self.isSelected = isSelected
        self.onSelect = onSelect
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)

                    Text(modelID)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    LCAgentModelModalityIconsRow(
                        contextWindow: contextWindow,
                        supportsText: supportsText,
                        supportsVision: supportsVision,
                        supportsAudio: supportsAudio,
                        supportsVideo: supportsVideo,
                        supportsDocuments: supportsDocuments,
                        supportsThinking: supportsThinking,
                        supportsImageGeneration: supportsImageGeneration,
                        supportsTools: supportsTools,
                        isTextOnly: isTextOnly
                    )
                }

                Spacer(minLength: 8)

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.tint)
                        .accessibilityLabel("Selected model")
                }
            }
            .padding(.vertical, 3)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Top-Bar Studio Trigger Button

/// Compact top-bar Studio / AI Agent trigger button placed in `.topBarLeading`.
/// Reads `LCAgentSessionManager.shared.statusSummary` directly so the enclosing
/// app list does not invalidate when agent streaming status changes.
struct LCAgentTopBarButton: View {
    let action: () -> Void
    private let manager = LCAgentSessionManager.shared

    var body: some View {
        let status = manager.statusSummary
        LCTopBarStatusButton(
            systemImage: status.hasPendingQuestions ? "questionmark.bubble.fill" : "sparkles",
            isBusy: status.isRunning && !status.hasPendingQuestions,
            badgeColor: status.hasPendingQuestions ? .orange : nil,
            accessibilityLabelText: accessibilityTitle(for: status),
            accessibilityHintText: "Opens LiveContainer Studio with AI Agent, IDE, and Binary Dumps.",
            largeContentTitle: "Studio",
            action: action
        )
    }

    private func accessibilityTitle(for status: LCAgentStatusSummary) -> String {
        if status.hasPendingQuestions {
            return "Studio AI Agent — Question Pending"
        } else if status.isRunning {
            return "Studio AI Agent — Running"
        }
        return "Open LiveContainer Studio"
    }
}

// MARK: - TabView Bottom Accessory MiniPlayer

/// Sleek Liquid Glass MiniPlayer status bar hosted inside `TabView.tabViewBottomAccessory`.
struct LCAgentStatusAccessoryBar: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    let status: LCAgentStatusSummary
    let onTap: () -> Void

    var body: some View {
        let headline = status.hasPendingQuestions
            ? "Agent Needs Input"
            : (LCAgentDisplayHelpers.nonEmpty(status.phaseText) ?? LCAgentDisplayHelpers.nonEmpty(status.sessionTitle) ?? "Studio Agent")
        let subtitle = LCAgentDisplayHelpers.nonEmpty(status.detailText)
            ?? LCAgentDisplayHelpers.nonEmpty(status.sessionTitle)
            ?? (status.hasPendingQuestions ? "Tap to answer pending question" : "Working in background…")

        Button(action: onTap) {
            if placement == .inline {
                HStack(spacing: 8) {
                    accessoryIcon
                        .frame(width: 20, height: 20)

                    Text(headline)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if status.hasPendingQuestions {
                        Image(systemName: "bubble.left.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 36)
                .contentShape(Capsule())
            } else {
                HStack(spacing: 10) {
                    accessoryIcon
                        .frame(width: 24, height: 24)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(headline)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 8)

                    if status.hasPendingQuestions {
                        LCAgentBadgePill("Reply", systemImage: "bubble.left.fill", tint: .orange)
                    } else {
                        Image(systemName: "chevron.up")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(headline). \(subtitle)")
        .accessibilityHint("Opens the Studio AI Agent sheet.")
    }

    @ViewBuilder
    private var accessoryIcon: some View {
        if status.hasPendingQuestions {
            Image(systemName: "questionmark.bubble.fill")
                .font(.body.weight(.semibold))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
        } else if status.isRunning {
            ProgressView()
                .controlSize(.small)
        } else {
            Image(systemName: "sparkles")
                .font(.body.weight(.semibold))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Live Write Preview Card

/// Displays an in-progress streaming file write with animated numeric line count.
struct LCAgentLiveWriteCard: View {
    let toolName: String
    let filePath: String
    let lineCount: Int
    let byteCount: Int
    let tailLines: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let preview = LCAgentDisplayHelpers.tailLines(of: tailLines, maxLines: 10)
        let greenForeground = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .green, colorScheme: colorScheme)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.mini)
                Image(systemName: "doc.text.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text(LCAgentDisplayHelpers.fileDisplayName(for: filePath))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                Text("+^[\(lineCount) line](inflect: true)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(greenForeground)
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: lineCount)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background {
                        Capsule()
                            .fill(Color.green.opacity(colorScheme == .light ? 0.14 : 0.20))
                    }
            }

            HStack(spacing: 6) {
                if !toolName.isEmpty {
                    Text(toolName)
                        .font(.caption2.monospaced().weight(.medium))
                        .foregroundStyle(.secondary)
                }
                if filePath.contains("/") {
                    Text(filePath)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if byteCount > 0 {
                    Spacer(minLength: 4)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if !preview.isEmpty {
                ScrollView(.horizontal) {
                    Text(preview)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .scrollIndicators(.hidden)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(uiColor: .tertiarySystemGroupedBackground))
                }
            }
        }
        .padding(12)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Writing \(filePath), \(lineCount) lines")
    }
}

// MARK: - Inline Unified Diff Card

/// Displays file diff statistics (`+N -M`), proportional change bar, and expandable hunk preview.
struct LCAgentDiffCard: View {
    let filePath: String
    let additions: Int
    let deletions: Int
    let unifiedDiff: String
    var onOpenInIDE: (() -> Void)? = nil

    @State private var isExpanded = false
    @State private var copyTick = 0
    @State private var copiedDiff = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.lcAgentOpenFileInBuilder) private var envOpenFileInBuilder

    private var additionForeground: Color {
        LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .green, colorScheme: colorScheme)
    }

    private var deletionForeground: Color {
        LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .red, colorScheme: colorScheme)
    }

    private var diffStatsView: some View {
        HStack(spacing: 6) {
            Text("+\(additions)")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(additionForeground)
            Text("-\(deletions)")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(deletionForeground)
            LCAgentDiffChangeBar(additions: additions, deletions: deletions)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                if reduceMotion {
                    isExpanded.toggle()
                } else {
                    withAnimation(.snappy(duration: 0.22)) {
                        isExpanded.toggle()
                    }
                }
            } label: {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Image(systemName: "doc.badge.gearshape")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tint)
                                    .accessibilityHidden(true)

                                Text(LCAgentDisplayHelpers.fileDisplayName(for: filePath))
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)

                                Spacer(minLength: 6)

                                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }

                            if filePath.contains("/") {
                                Text(filePath)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                            }

                            diffStatsView
                        }
                        .padding(.vertical, 4)
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) {
                                Image(systemName: "doc.badge.gearshape")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tint)
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(LCAgentDisplayHelpers.fileDisplayName(for: filePath))
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if filePath.contains("/") {
                                        Text(filePath)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }

                                Spacer(minLength: 6)

                                diffStatsView
                                    .fixedSize()

                                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Image(systemName: "doc.badge.gearshape")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tint)
                                        .accessibilityHidden(true)

                                    Text(LCAgentDisplayHelpers.fileDisplayName(for: filePath))
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)

                                    Spacer(minLength: 6)

                                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                }

                                diffStatsView
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(filePath), \(additions) additions, \(deletions) deletions")
            .accessibilityHint(isExpanded ? "Collapses diff preview." : "Expands unified diff preview.")

            if isExpanded {
                let openBuilderAction: (() -> Void)? = onOpenInIDE ?? envOpenFileInBuilder.map { open in
                    { open(filePath) }
                }

                LCAgentRichDiffView(
                    unifiedDiff: unifiedDiff,
                    filePath: filePath,
                    isClosed: true,
                    showsHeader: false
                )

                HStack(spacing: 8) {
                    Spacer(minLength: 0)

                    Button {
                        UIPasteboard.general.string = unifiedDiff
                        copiedDiff = true
                        copyTick += 1
                    } label: {
                        Label(copiedDiff ? "Copied" : "Copy Diff", systemImage: copiedDiff ? "checkmark" : "doc.on.doc")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(copiedDiff ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                            .padding(.horizontal, 10)
                            .frame(minHeight: 40)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .sensoryFeedback(.success, trigger: copyTick)
                    .accessibilityLabel(copiedDiff ? "Diff copied" : "Copy unified diff")

                    if let openBuilderAction {
                        Button {
                            openBuilderAction()
                        } label: {
                            Label("Open in Builder", systemImage: "hammer.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .frame(minHeight: 40)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            copiedDiff = false
        }
    }
}

private struct LCAgentDiffChangeBar: View {
    let additions: Int
    let deletions: Int

    var body: some View {
        LCAgentRichDiffChangeMeter(additions: additions, deletions: deletions)
    }
}

// MARK: - Expandable Tool Call Card

struct LCAgentToolCallCard: View {
    let toolName: String
    let summary: String
    let argumentsText: String
    let outputText: String?
    let isRunning: Bool
    let isError: Bool
    let durationSeconds: Double?
    var dumpId: String? = nil
    var onOpenDump: ((String) -> Void)? = nil

    @State private var isExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.lcAgentOpenFileInBuilder) private var openFileInBuilder

    private static let dumpInspectorToolNames: Set<String> = [
        "dump_create_from_app",
        "dump_summary",
        "dump_search",
        "dump_read_file"
    ]

    static func extractedDumpId(
        from toolCall: LCAgentToolCall,
        result: LCAgentToolResultPayload?
    ) -> String? {
        guard dumpInspectorToolNames.contains(toolCall.name),
              result?.isError == false else {
            return nil
        }

        if let args = toolCall.decodedArguments() {
            if let raw = args["dump_id"]?.stringValue ?? args["dumpId"]?.stringValue,
               let cleaned = sanitizeDumpIdCandidate(raw) {
                return cleaned
            }
        }

        if let content = result?.content,
           let parsed = extractDumpId(fromContent: content) {
            return parsed
        }

        return nil
    }

    static func extractedDumpId(
        toolName: String,
        argumentsText: String,
        outputText: String?,
        isError: Bool
    ) -> String? {
        guard dumpInspectorToolNames.contains(toolName),
              !isError,
              let outputText else {
            return nil
        }

        if !argumentsText.isEmpty,
           let data = argumentsText.data(using: .utf8),
           let value = try? JSONDecoder().decode(LCJSONValue.self, from: data),
           case .object(let args) = value {
            if let raw = args["dump_id"]?.stringValue ?? args["dumpId"]?.stringValue,
               let cleaned = sanitizeDumpIdCandidate(raw) {
                return cleaned
            }
        }

        return extractDumpId(fromContent: outputText)
    }

    private static func extractDumpId(fromContent content: String) -> String? {
        guard !content.isEmpty else { return nil }
        let lines = content.split(whereSeparator: \.isNewline)

        // Pass 1: explicit key-value lines (e.g. "- dump_id: <id>", "dumpId: <id>", "dump_id=<id>")
        for rawLine in lines.prefix(40) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            for marker in ["dump_id:", "dumpid:", "dump_id=", "dumpid="] {
                if let range = line.range(of: marker, options: .caseInsensitive) {
                    let tail = String(line[range.upperBound...])
                    if let candidate = firstTokenCandidate(in: tail) {
                        return candidate
                    }
                }
            }
        }

        // Pass 2: tool header conventions ("Created organized dump ...", "Manifest for <id>:", "Dump '<id>' ...")
        for rawLine in lines.prefix(12) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            if let range = line.range(of: "created organized dump", options: .caseInsensitive) {
                var tail = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if tail.hasPrefix(":") {
                    tail = String(tail.dropFirst()).trimmingCharacters(in: .whitespaces)
                }
                if let candidate = firstTokenCandidate(in: tail) {
                    return candidate
                }
            }

            if line.hasPrefix("Manifest for ") {
                let tail = String(line.dropFirst("Manifest for ".count))
                if let candidate = firstTokenCandidate(in: tail) {
                    return candidate
                }
            }

            if line.hasPrefix("Dump '") {
                let afterQuote = line.dropFirst("Dump '".count)
                if let endQuote = afterQuote.firstIndex(of: "'") {
                    let raw = String(afterQuote[..<endQuote])
                    if let candidate = sanitizeDumpIdCandidate(raw) {
                        return candidate
                    }
                }
            }
        }

        return nil
    }

    private static func firstTokenCandidate(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let delimiters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;|()[]{}"))
        let token: String
        if let range = trimmed.rangeOfCharacter(from: delimiters) {
            token = String(trimmed[..<range.lowerBound])
        } else {
            token = trimmed
        }
        return sanitizeDumpIdCandidate(token)
    }

    private static func sanitizeDumpIdCandidate(_ raw: String) -> String? {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'`():,.;"))
        let cleaned = raw.trimmingCharacters(in: trimChars)
        guard !cleaned.isEmpty,
              !cleaned.contains("/"),
              !cleaned.contains("\\"),
              cleaned.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return nil
        }
        let lower = cleaned.lowercased()
        guard lower != "nil",
              lower != "null",
              lower != "none",
              lower != "for",
              lower != "from",
              lower != "of",
              lower != "in" else {
            return nil
        }
        return cleaned
    }

    private var resolvedDumpId: String? {
        guard !isRunning, !isError else { return nil }
        if let explicit = LCAgentDisplayHelpers.nonEmpty(dumpId) {
            return explicit
        }
        return Self.extractedDumpId(
            toolName: toolName,
            argumentsText: argumentsText,
            outputText: outputText,
            isError: isError
        )
    }

    private var isFileEditTool: Bool {
        (toolName == "write_file" || toolName == "edit_file") && !isError
    }

    var body: some View {
        let actionDumpId = resolvedDumpId
        let showsOpenDumpAction = actionDumpId != nil && onOpenDump != nil
        let extractedArgPath = isFileEditTool
            ? LCAgentUnifiedDiffParser.extractFilePath(fromArgumentsJSON: argumentsText)
            : nil
        let extractedDiffInfo = (isFileEditTool && !isRunning)
            ? outputText.flatMap { LCAgentUnifiedDiffParser.extractEmbeddedDiff(from: $0) }
            : nil
        let parsedDiff = extractedDiffInfo.map {
            LCAgentUnifiedDiffParser.parse($0.diff, explicitFilePath: extractedArgPath)
        }
        let resolvedEditPath = extractedArgPath ?? parsedDiff?.resolvedFilePath

        VStack(alignment: .leading, spacing: 6) {
            Button {
                if reduceMotion {
                    isExpanded.toggle()
                } else {
                    withAnimation(.snappy(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    statusGlyph

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(toolName)
                                .font(.caption.monospaced().weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            if let durationSeconds, !isRunning {
                                Text(LCAgentDisplayHelpers.formatDuration(durationSeconds))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if !summary.isEmpty {
                            Text(summary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }

                    Spacer(minLength: 6)

                    if let parsedDiff, parsedDiff.additions > 0 || parsedDiff.deletions > 0 {
                        HStack(spacing: 4) {
                            Text("+\(parsedDiff.additions)")
                                .foregroundStyle(LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .green, colorScheme: colorScheme))
                            Text("-\(parsedDiff.deletions)")
                                .foregroundStyle(LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .red, colorScheme: colorScheme))
                        }
                        .font(.caption2.monospacedDigit().weight(.bold))
                        .fixedSize()
                    }

                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Tool \(toolName), \(isRunning ? "running" : (isError ? "failed" : "completed"))")
            .accessibilityHint(isExpanded ? "Collapses tool details." : "Expands tool arguments and result.")

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    if let extractedDiffInfo {
                        LCAgentRichDiffView(
                            unifiedDiff: extractedDiffInfo.diff,
                            filePath: resolvedEditPath,
                            isClosed: !isRunning,
                            showsHeader: true
                        )

                        if !extractedDiffInfo.summaryText.isEmpty {
                            Text(extractedDiffInfo.summaryText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 2)
                        }
                    }

                    if !argumentsText.isEmpty {
                        LCAgentToolPayloadBlock(title: "Arguments", payload: argumentsText, tint: .secondary)
                    }

                    if extractedDiffInfo == nil, let outputText, !outputText.isEmpty {
                        LCAgentToolPayloadBlock(
                            title: isError ? "Error Output" : "Result",
                            payload: outputText,
                            tint: isError ? .red : .primary
                        )
                    }

                    if extractedDiffInfo == nil, let resolvedEditPath, let openFileInBuilder {
                        HStack {
                            Spacer(minLength: 0)
                            Button {
                                openFileInBuilder(resolvedEditPath)
                            } label: {
                                Label("Open in Builder", systemImage: "hammer.fill")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: 40)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                        }
                    }
                }
                .padding(.bottom, showsOpenDumpAction ? 2 : 6)
            }

            if let actionDumpId, let onOpenDump {
                HStack {
                    Spacer(minLength: 0)
                    Button {
                        onOpenDump(actionDumpId)
                    } label: {
                        Label("Open in Dumps", systemImage: "archivebox.fill")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .fixedSize()
                    .accessibilityLabel("Open in Dumps")
                    .accessibilityHint("Opens organized binary dump \(actionDumpId) in the Dumps tab.")
                }
                .padding(.bottom, 6)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(isError ? Color.red.opacity(0.08) : Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isError ? Color.red.opacity(0.28) : Color.primary.opacity(0.08), lineWidth: 0.75)
        }
    }

    @ViewBuilder
    private var statusGlyph: some View {
        if isRunning {
            ProgressView()
                .controlSize(.mini)
        } else if isError {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
                .accessibilityHidden(true)
        }
    }
}

private struct LCAgentToolPayloadBlock: View {
    let title: String
    let payload: String
    let tint: Color

    @State private var copyTick = 0
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = payload
                    copyTick += 1
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.success, trigger: copyTick)
                .accessibilityLabel("Copy \(title)")
            }

            ScrollView(.vertical) {
                Text(payload)
                    .font(.caption2.monospaced())
                    .foregroundStyle(tint)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 160)
            .padding(8)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(uiColor: .tertiarySystemGroupedBackground))
            }
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

// MARK: - Collapsible Thinking Card

struct LCAgentThinkingCard: View {
    let thinkingText: String
    let isStreaming: Bool

    @State private var isExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if reduceMotion {
                    isExpanded.toggle()
                } else {
                    withAnimation(.snappy(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if isStreaming {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "brain.head.profile")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    Text(isStreaming ? "Thinking…" : "Thought Process")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isStreaming ? "Agent is thinking" : "Agent thought process")
            .accessibilityHint(isExpanded ? "Collapses reasoning text." : "Expands reasoning text.")

            if isExpanded {
                ScrollView(.vertical) {
                    Text(thinkingText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 180)
                .padding(.bottom, 6)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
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

struct LCAgentEncryptedReasoningCapsule: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock.shield")
                .font(.caption2.weight(.semibold))
                .accessibilityHidden(true)
            Text("Encrypted reasoning preserved for next turn")
                .font(.caption2)
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background {
            Capsule()
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            Capsule()
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Interactive Ask-User Question Card

struct LCAgentQuestionCard: View {
    let questions: [LCAgentQuestion]
    let onSubmit: ([String: String]) -> Void
    var onCancel: () -> Void = { LCAgentSessionManager.shared.cancelRun() }

    @State private var selectedOptions: [String: String] = [:]
    @State private var customAnswers: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(questions.count == 1 ? "Agent Question" : "Agent Questions (\(questions.count))")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                LCAgentBadgePill("Input Needed", tint: .orange)
            }

            ForEach(questions) { question in
                LCAgentSingleQuestionBlock(
                    question: question,
                    selectedOption: selectedOptions[question.id],
                    customAnswer: customAnswerBinding(for: question.id),
                    onSelectOption: { option in
                        selectedOptions[question.id] = option
                        customAnswers[question.id] = ""
                    }
                )
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Button("Cancel", role: .cancel, action: onCancel)
                        .buttonStyle(.bordered)
                        .controlSize(.regular)

                    Button {
                        submitCollectedAnswers()
                    } label: {
                        Label("Submit Answer", systemImage: "paperplane.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .buttonSizing(.flexible)
                    .disabled(!allQuestionsAnswered)
                }

                VStack(spacing: 8) {
                    Button {
                        submitCollectedAnswers()
                    } label: {
                        Label("Submit Answer", systemImage: "paperplane.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .buttonSizing(.flexible)
                    .disabled(!allQuestionsAnswered)

                    Button("Cancel", role: .cancel, action: onCancel)
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .buttonSizing(.flexible)
                }
            }
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        }
        .onChange(of: questions.map(\.id)) { _, _ in
            selectedOptions = [:]
            customAnswers = [:]
        }
        .onChange(of: questions) { _, _ in
            selectedOptions = [:]
            customAnswers = [:]
        }
    }

    private func customAnswerBinding(for questionID: String) -> Binding<String> {
        Binding(
            get: { customAnswers[questionID] ?? "" },
            set: { customAnswers[questionID] = $0 }
        )
    }

    private var allQuestionsAnswered: Bool {
        guard !questions.isEmpty else { return false }
        return questions.allSatisfy { resolvedAnswer(for: $0) != nil }
    }

    private func resolvedAnswer(for question: LCAgentQuestion) -> String? {
        let custom = customAnswers[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if question.allowFreeText && !custom.isEmpty {
            return custom
        }
        if let chosen = selectedOptions[question.id], !chosen.isEmpty {
            return chosen
        }
        if !custom.isEmpty {
            return custom
        }
        return nil
    }

    private func submitCollectedAnswers() {
        var result: [String: String] = [:]
        for question in questions {
            if let answer = resolvedAnswer(for: question) {
                result[question.id] = answer
            }
        }
        guard !result.isEmpty else { return }
        onSubmit(result)
    }
}

private struct LCAgentSingleQuestionBlock: View {
    let question: LCAgentQuestion
    let selectedOption: String?
    @Binding var customAnswer: String
    let onSelectOption: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(question.prompt)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)

            if !question.options.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(question.options.enumerated()), id: \.offset) { _, option in
                        let isSelected = selectedOption == option && customAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

                        Button {
                            customAnswer = ""
                            onSelectOption(option)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                                    .font(.subheadline)
                                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                                    .accessibilityHidden(true)
                                Text(option)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .frame(minHeight: 44)
                            .background {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(isSelected ? Color.accentColor.opacity(0.14) : Color(uiColor: .tertiarySystemGroupedBackground))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }

            if question.allowFreeText || question.options.isEmpty {
                TextField(question.options.isEmpty ? "Type your answer…" : "Or enter a custom answer…", text: $customAnswer)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(minHeight: 44)
                    .background {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color(uiColor: .tertiarySystemGroupedBackground))
                    }
            }
        }
    }
}

// MARK: - Queued Steering Chip

struct LCAgentQueuedSteerChip: View {
    let text: String
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.turn.down.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tint)
                .padding(.leading, 10)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove queued steer: \(text)")
        }
        .frame(minHeight: 44)
        .glassEffect(.regular, in: .capsule)
    }
}

// MARK: - Contextual Actionable Error & Recovery Banner

struct LCAgentInterruptedBanner: View {
    let title: String
    let detail: String
    let errorKind: LCAgentErrorKind?
    let showResume: Bool
    let onResume: () -> Void
    let onRetry: () -> Void
    let onOpenSettings: () -> Void
    let onSwitchModel: () -> Void
    let onNewSession: () -> Void
    let onDismiss: () -> Void

    @State private var copyTick = 0
    @State private var copied = false

    private var accentColor: Color {
        switch errorKind {
        case .auth, .invalidURL, .serverError:
            return .red
        case .modelNotFound, .rateLimited, .contextFull, .network, .other, .cancelled, .none:
            return .orange
        }
    }

    private var iconName: String {
        switch errorKind {
        case .auth:
            return "key.slash.fill"
        case .invalidURL:
            return "link.badge.plus"
        case .modelNotFound:
            return "cpu"
        case .rateLimited:
            return "hourglass.badge.exclamationmark"
        case .contextFull:
            return "rectangle.stack.badge.minus"
        case .network:
            return "wifi.exclamationmark"
        case .serverError:
            return "server.rack"
        case .cancelled, .other, .none:
            return "exclamationmark.triangle.fill"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: iconName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(accentColor)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)

                HStack(spacing: 0) {
                    if !detail.isEmpty {
                        Button {
                            UIPasteboard.general.string = detail
                            copyTick += 1
                            copied = true
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .sensoryFeedback(.success, trigger: copyTick)
                        .accessibilityLabel(copied ? "Error copied" : "Copy error details")
                    }

                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss error banner")
                }
                .padding(.vertical, -8)
                .padding(.trailing, -8)
            }

            if !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    actionButtons(flexible: false)
                    Spacer(minLength: 0)
                }

                VStack(alignment: .leading, spacing: 8) {
                    actionButtons(flexible: true)
                }
            }
        }
        .padding(12)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(accentColor.opacity(0.35), lineWidth: 0.9)
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            copied = false
        }
    }

    @ViewBuilder
    private func actionButtons(flexible: Bool) -> some View {
        let sizing: ButtonSizing = flexible ? .flexible : .automatic

        if showResume {
            Button(action: onResume) {
                Label("Resume", systemImage: "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .buttonSizing(sizing)

            Button(action: onRetry) {
                Label("Retry", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .buttonSizing(sizing)
        } else {
            switch errorKind {
            case .auth, .invalidURL:
                Button(action: onOpenSettings) {
                    Label("Open Settings", systemImage: "key.fill")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .buttonSizing(sizing)

                Button(action: onRetry) {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .buttonSizing(sizing)

            case .modelNotFound:
                Button(action: onSwitchModel) {
                    Label("Switch Model", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .buttonSizing(sizing)

                Button(action: onOpenSettings) {
                    Label("Open Settings", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .buttonSizing(sizing)

            case .contextFull:
                Button(action: onNewSession) {
                    Label("New Session", systemImage: "square.and.pencil")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .buttonSizing(sizing)

            case .rateLimited, .network, .serverError, .other, .cancelled, .none:
                Button(action: onRetry) {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .buttonSizing(sizing)
            }
        }
    }
}

// MARK: - Session History Sheet

struct LCAgentSessionHistorySheet: View {
    @Environment(\.dismiss) private var dismiss
    private let manager = LCAgentSessionManager.shared

    @State private var pendingRenameSession: LCAgentSessionSummary?
    @State private var renameTitleDraft = ""
    @State private var pendingDeleteSession: LCAgentSessionSummary?

    var body: some View {
        NavigationStack {
            List {
                if manager.sessions.isEmpty {
                    ContentUnavailableView(
                        "No Conversations Yet",
                        systemImage: "bubble.left.and.bubble.right",
                        description: Text("Start a new AI Agent session to inspect apps, dumps, or Studio projects.")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    let currentThreadId = LCAgentDisplayHelpers.unwrapThread(manager.currentThread)?.id
                    ForEach(manager.sessions) { session in
                        let isActive = session.id == currentThreadId
                        LCAgentSessionRow(
                            title: session.title,
                            updatedAt: session.updatedAt,
                            messageCount: session.messageCount,
                            isActive: isActive,
                            onSelect: {
                                manager.switchSession(id: session.id)
                                dismiss()
                            }
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                pendingDeleteSession = session
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }

                            Button {
                                renameTitleDraft = session.title
                                pendingRenameSession = session
                            } label: {
                                Label("Rename", systemImage: "pencil")
                            }
                            .tint(.blue)
                        }
                        .contextMenu {
                            Button {
                                renameTitleDraft = session.title
                                pendingRenameSession = session
                            } label: {
                                Label("Rename Session", systemImage: "pencil")
                            }

                            Button(role: .destructive) {
                                pendingDeleteSession = session
                            } label: {
                                Label("Delete Session", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Agent Sessions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        manager.createNewSession(projectId: manager.activeProjectId)
                        dismiss()
                    } label: {
                        Label("New Session", systemImage: "square.and.pencil")
                    }
                }
            }
            .alert("Rename Session", item: $pendingRenameSession) { session in
                TextField("Session title", text: $renameTitleDraft)
                Button("Save") {
                    let trimmed = renameTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        manager.renameSession(id: session.id, title: trimmed)
                    }
                }
                .disabled(renameTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Enter a new title for this conversation.")
            }
            .confirmationDialog(
                "Delete Session?",
                item: $pendingDeleteSession,
                titleVisibility: .visible
            ) { session in
                Button(
                    "Delete \"\(session.title.isEmpty ? "Untitled Session" : session.title)\"",
                    role: .destructive
                ) {
                    manager.deleteSession(id: session.id)
                }
                Button("Cancel", role: .cancel) {}
            } message: { session in
                Text("This permanently removes the conversation (^[\(session.messageCount) message](inflect: true)) from LiveContainer Studio.")
            }
        }
    }
}

private struct LCAgentSessionRow: View {
    let title: String
    let updatedAt: Date
    let messageCount: Int
    let isActive: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title.isEmpty ? "Untitled Session" : title)
                        .font(.body.weight(isActive ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    HStack(spacing: 8) {
                        Text(LCAgentDisplayHelpers.formatTimestamp(updatedAt))
                        Text("·")
                        Text("^[\(messageCount) message](inflect: true)")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if isActive {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.tint)
                        .accessibilityLabel("Current session")
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

// MARK: - APFS Checkpoint Sheet

struct LCAgentCheckpointSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let manager = LCAgentSessionManager.shared

    @State private var checkpoints: [LCAgentCheckpoint] = []
    @State private var newLabel = ""
    @State private var pendingRestore: LCAgentCheckpoint?
    @State private var errorMessage: String?
    @State private var statusBanner: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            TextField("Checkpoint label (optional)", text: $newLabel)
                                .textFieldStyle(.plain)
                            Button {
                                createCheckpoint()
                            } label: {
                                Text("Snapshot")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                            .disabled(manager.activeProjectId == nil)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            TextField("Checkpoint label (optional)", text: $newLabel)
                                .textFieldStyle(.plain)
                            Button {
                                createCheckpoint()
                            } label: {
                                Text("Snapshot")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                            .buttonSizing(.flexible)
                            .disabled(manager.activeProjectId == nil)
                        }
                    }
                } header: {
                    Text("Create Workspace Snapshot")
                } footer: {
                    Text(
                        manager.activeProjectId == nil
                            ? "Select or create a Studio project first to create an APFS snapshot."
                            : "Creates a fast APFS copy-on-write snapshot of the active Studio project so you can safely roll back agent edits."
                    )
                }

                if let statusBanner {
                    Section {
                        Label(statusBanner, systemImage: "checkmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.green)
                    }
                }

                Section {
                    if checkpoints.isEmpty {
                        ContentUnavailableView(
                            "No Checkpoints",
                            systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90",
                            description: Text("Manual snapshots and automatic pre-edit checkpoints appear here.")
                        )
                        .listRowBackground(Color.clear)
                    } else {
                        ForEach(checkpoints) { checkpoint in
                            LCAgentCheckpointRow(
                                label: checkpoint.label,
                                createdAt: checkpoint.createdAt,
                                fileCount: checkpoint.fileCount,
                                isRestoreDisabled: manager.isRunning,
                                onRestore: {
                                    pendingRestore = checkpoint
                                }
                            )
                        }
                    }
                } header: {
                    Text("Saved Checkpoints (\(checkpoints.count))")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Checkpoints")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        reloadCheckpoints()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Reload Checkpoints")
                }
            }
            .confirmationDialog(
                "Restore Checkpoint?",
                item: $pendingRestore,
                titleVisibility: .visible
            ) { checkpoint in
                Button("Restore \"\(checkpoint.label)\"", role: .destructive) {
                    restore(checkpoint)
                }
                Button("Cancel", role: .cancel) {}
            } message: { checkpoint in
                Text("This replaces the current workspace files with the snapshot from \(LCAgentDisplayHelpers.formatTimestamp(checkpoint.createdAt)).")
            }
            .alert("Checkpoint Error", item: $errorMessage) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .onAppear {
                reloadCheckpoints()
            }
        }
    }

    private func reloadCheckpoints() {
        checkpoints = manager.listCheckpoints()
    }

    private func createCheckpoint() {
        let trimmed = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = trimmed.isEmpty ? "Manual Snapshot" : trimmed
        do {
            _ = try manager.createManualCheckpoint(label: label)
            newLabel = ""
            statusBanner = "Saved checkpoint \"\(label)\"."
            reloadCheckpoints()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func restore(_ checkpoint: LCAgentCheckpoint) {
        do {
            try manager.restoreCheckpoint(checkpoint)
            statusBanner = "Restored \"\(checkpoint.label)\"."
            reloadCheckpoints()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct LCAgentCheckpointRow: View {
    let label: String
    let createdAt: Date
    let fileCount: Int
    let isRestoreDisabled: Bool
    let onRestore: () -> Void

    private var metadataView: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)
            HStack(spacing: 6) {
                Text(LCAgentDisplayHelpers.formatTimestamp(createdAt))
                if fileCount > 0 {
                    Text("·")
                    Text("^[\(fileCount) file](inflect: true)")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                metadataView
                Spacer(minLength: 8)
                Button("Restore", action: onRestore)
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(isRestoreDisabled)
            }

            VStack(alignment: .leading, spacing: 8) {
                metadataView
                Button("Restore", action: onRestore)
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .buttonSizing(.flexible)
                    .disabled(isRestoreDisabled)
            }
        }
        .frame(minHeight: 44)
    }
}

// MARK: - Fresh-Eyes Code Review Sheet

struct LCAgentReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let manager = LCAgentSessionManager.shared

    var body: some View {
        let selectedCount = manager.reviewFindings.filter(\.isSelected).count
        let hasFileChanges = !manager.currentThread.fileChanges.isEmpty

        NavigationStack {
            List {
                if manager.isReviewing {
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Running Fresh-Eyes Review…")
                                    .font(.subheadline.weight(.semibold))
                                Text("Auditing recent diffs, Swift 6 concurrency, and edge cases.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                if manager.reviewFindings.isEmpty && !manager.isReviewing {
                    Section {
                        ContentUnavailableView(
                            "No Review Findings",
                            systemImage: "checkmark.seal",
                            description: Text("Run a Fresh-Eyes Review to scan the active project and recent edits for bugs or regressions.")
                        )
                        .listRowBackground(Color.clear)
                    }
                } else if !manager.reviewFindings.isEmpty {
                    Section {
                        ForEach(manager.reviewFindings) { finding in
                            LCAgentReviewFindingRow(
                                title: finding.title,
                                detail: finding.detail,
                                severity: finding.severity,
                                filePath: finding.file,
                                lineNumber: finding.line,
                                isSelected: finding.isSelected,
                                onToggle: {
                                    toggleSelection(for: finding.id)
                                }
                            )
                        }
                    } header: {
                        Text("Findings (\(manager.reviewFindings.count))")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !manager.reviewFindings.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            Text("\(selectedCount) selected")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                manager.fixSelectedReviewFindings()
                                dismiss()
                            } label: {
                                Label("Fix Selected", systemImage: "wand.and.stars")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                            .disabled(selectedCount == 0 || manager.isRunning)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("\(selectedCount) selected")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                            Button {
                                manager.fixSelectedReviewFindings()
                                dismiss()
                            } label: {
                                Label("Fix Selected", systemImage: "wand.and.stars")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                            .buttonSizing(.flexible)
                            .disabled(selectedCount == 0 || manager.isRunning)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }
            }
            .navigationTitle("Fresh-Eyes Review")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await manager.runFreshEyesReview() }
                    } label: {
                        Label("Run Review", systemImage: "sparkles.rectangle.stack")
                    }
                    .disabled(manager.isReviewing || manager.isRunning || !hasFileChanges)
                }
            }
        }
    }

    private func toggleSelection(for id: UUID) {
        if let index = manager.reviewFindings.firstIndex(where: { $0.id == id }) {
            manager.reviewFindings[index].isSelected.toggle()
        }
    }
}

private struct LCAgentReviewFindingRow: View {
    let title: String
    let detail: String
    let severity: String
    let filePath: String?
    let lineNumber: Int?
    let isSelected: Bool
    let onToggle: () -> Void

    var body: some View {
        let tint = LCAgentDisplayHelpers.severityTint(for: severity)

        Button(action: onToggle) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        LCAgentBadgePill(
                            severity.capitalized,
                            systemImage: LCAgentDisplayHelpers.severityIcon(for: severity),
                            tint: tint
                        )
                        if let filePath, !filePath.isEmpty {
                            Text(locationLabel(filePath: filePath, line: lineNumber))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)

                    if !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 4)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(severity) finding: \(title)")
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityHint("Toggles whether this finding is included in Fix Selected.")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func locationLabel(filePath: String, line: Int?) -> String {
        let name = LCAgentDisplayHelpers.fileDisplayName(for: filePath)
        if let line, line > 0 {
            return "\(name):\(line)"
        }
        return name
    }
}

// MARK: - Turn Version Pager Pill

struct LCAgentVersionPagerPill: View {
    let activeIndex: Int
    let count: Int
    let isDisabled: Bool
    let onSelect: (Int) -> Void

    var body: some View {
        let safeCount = max(1, count)
        let clampedIndex = min(max(0, activeIndex), safeCount - 1)
        let canStepBack = !isDisabled && clampedIndex > 0
        let canStepForward = !isDisabled && clampedIndex < safeCount - 1

        HStack(spacing: 0) {
            Button {
                guard canStepBack else { return }
                onSelect(clampedIndex - 1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(canStepBack ? Color.primary : Color.secondary.opacity(0.35))
                    .frame(minWidth: 34, minHeight: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canStepBack)
            .accessibilityLabel("Previous response version")

            Text("\(clampedIndex + 1)/\(safeCount)")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(Color.secondary)
                .fixedSize()
                .accessibilityLabel("Version \(clampedIndex + 1) of \(safeCount)")

            Button {
                guard canStepForward else { return }
                onSelect(clampedIndex + 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(canStepForward ? Color.primary : Color.secondary.opacity(0.35))
                    .frame(minWidth: 34, minHeight: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canStepForward)
            .accessibilityLabel("Next response version")
        }
        .background {
            Capsule()
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            Capsule()
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        }
        .sensoryFeedback(.selection, trigger: clampedIndex)
    }
}

// MARK: - Collapsible Turn File Changes Chip

struct LCAgentTurnChangesChip: View {
    let changes: [LCAgentFileChangeSummary]
    let onOpenSessionChanges: () -> Void
    let onOpenFileDiff: (LCAgentFileChangeSummary) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var isExpanded = false

    private struct DeduplicatedEntry: Identifiable {
        var id: String { filePath }
        let filePath: String
        let editCount: Int
        let additions: Int
        let deletions: Int
        let representativeChange: LCAgentFileChangeSummary
    }

    private var deduplicatedEntries: [DeduplicatedEntry] {
        var editsByPath: [String: [LCAgentFileChangeSummary]] = [:]
        var orderedPaths: [String] = []

        for change in changes {
            if editsByPath[change.filePath] == nil {
                orderedPaths.append(change.filePath)
            }
            editsByPath[change.filePath, default: []].append(change)
        }

        return orderedPaths.compactMap { path -> DeduplicatedEntry? in
            guard let edits = editsByPath[path], let latest = edits.last else { return nil }
            let additions = edits.reduce(0) { $0 + $1.addedLines }
            let deletions = edits.reduce(0) { $0 + $1.removedLines }
            return DeduplicatedEntry(
                filePath: path,
                editCount: edits.count,
                additions: additions,
                deletions: deletions,
                representativeChange: latest
            )
        }
    }

    var body: some View {
        let entries = deduplicatedEntries
        let totalAdditions = entries.reduce(0) { $0 + $1.additions }
        let totalDeletions = entries.reduce(0) { $0 + $1.deletions }
        let addColor = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .green, colorScheme: colorScheme)
        let delColor = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .red, colorScheme: colorScheme)

        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    if reduceMotion {
                        isExpanded.toggle()
                    } else {
                        withAnimation(.snappy(duration: 0.2)) {
                            isExpanded.toggle()
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.badge.gearshape")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)

                        Text("Edited ^[\(entries.count) file](inflect: true)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)

                        Text("·")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)

                        Text("+\(totalAdditions)")
                            .font(.caption.monospacedDigit().weight(.bold))
                            .foregroundStyle(addColor)
                            .fixedSize()

                        Text("−\(totalDeletions)")
                            .font(.caption.monospacedDigit().weight(.bold))
                            .foregroundStyle(delColor)
                            .fixedSize()

                        Spacer(minLength: 4)

                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edited \(entries.count) \(entries.count == 1 ? "file" : "files"), plus \(totalAdditions), minus \(totalDeletions)")
                .accessibilityHint(isExpanded ? "Collapses edited file list." : "Expands edited file list.")

                if isExpanded {
                    Divider()
                        .opacity(0.5)

                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(entries) { entry in
                            Button {
                                onOpenFileDiff(entry.representativeChange)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "doc.text")
                                        .font(.caption2)
                                        .foregroundStyle(Color.secondary)
                                        .accessibilityHidden(true)

                                    Text(LCAgentDisplayHelpers.fileDisplayName(for: entry.filePath))
                                        .font(.caption.monospaced().weight(.medium))
                                        .foregroundStyle(Color.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)

                                    if entry.editCount > 1 {
                                        Text("\(entry.editCount)×")
                                            .font(.caption2.monospacedDigit().weight(.semibold))
                                            .foregroundStyle(Color.secondary)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background {
                                                Capsule()
                                                    .fill(Color.primary.opacity(0.06))
                                            }
                                    }

                                    Spacer(minLength: 4)

                                    HStack(spacing: 4) {
                                        Text("+\(entry.additions)")
                                            .foregroundStyle(addColor)
                                        Text("−\(entry.deletions)")
                                            .foregroundStyle(delColor)
                                    }
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .fixedSize()

                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Color.secondary.opacity(0.6))
                                        .accessibilityHidden(true)
                                }
                                .padding(.horizontal, 12)
                                .frame(minHeight: 38)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Open diff for \(LCAgentDisplayHelpers.fileDisplayName(for: entry.filePath))")
                        }

                        Divider()
                            .opacity(0.5)

                        Button(action: onOpenSessionChanges) {
                            HStack(spacing: 6) {
                                Image(systemName: "doc.text.magnifyingglass")
                                    .font(.caption.weight(.semibold))
                                    .accessibilityHidden(true)
                                Text("View All Changes")
                                    .font(.caption.weight(.semibold))
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .accessibilityHidden(true)
                            }
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 40)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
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
}

// MARK: - Turn Details Popover

struct LCAgentTurnDetailsPopover: View {
    let message: LCAgentMessage

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: message.provider?.systemImage ?? "sparkles")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("Turn Details")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 4)
            }

            VStack(alignment: .leading, spacing: 6) {
                if let provider = message.provider {
                    detailRow(label: "Provider", value: provider.displayName)
                }

                if let modelID = LCAgentDisplayHelpers.nonEmpty(message.modelID) {
                    detailRow(label: "Model", value: modelID)
                }

                detailRow(
                    label: "Timestamp",
                    value: LCAgentDisplayHelpers.formatTimestamp(message.createdAt)
                )

                if let usage = message.usage {
                    Divider()
                        .padding(.vertical, 2)

                    detailRow(label: "Input Tokens", value: usage.inputTokens.formatted())
                    detailRow(label: "Output Tokens", value: usage.outputTokens.formatted())

                    let cachedRead = max(usage.cacheReadTokens, usage.cachedTokens)
                    if cachedRead > 0 {
                        detailRow(
                            label: "Cached Tokens",
                            value: cachedRead.formatted(),
                            valueTint: .green
                        )
                    }

                    if usage.cacheWriteTokens > 0 {
                        detailRow(label: "Cache Write", value: usage.cacheWriteTokens.formatted())
                    }

                    if usage.reasoningTokens > 0 {
                        detailRow(label: "Reasoning Tokens", value: usage.reasoningTokens.formatted())
                    }

                    detailRow(label: "Total Tokens", value: usage.totalTokens.formatted())

                    if let costUSD = usage.costUSD, costUSD > 0 {
                        detailRow(label: "Est. Cost", value: String(format: "$%.4f", costUSD))
                    }
                }
            }
        }
        .padding(14)
        .frame(minWidth: 230, idealWidth: 265, maxWidth: 320)
    }

    private func detailRow(
        label: String,
        value: String,
        valueTint: Color = .primary
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(Color.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(valueTint)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}
