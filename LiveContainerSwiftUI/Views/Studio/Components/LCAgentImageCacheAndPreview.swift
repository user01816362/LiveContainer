//
//  LCAgentImageCacheAndPreview.swift
//  LiveContainerSwiftUI
//
//  Off-main decoded image cache, save/copy/share helpers, cached base64 image view, and full-screen image preview sheet.
//

import Photos
import SwiftUI
import UIKit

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
