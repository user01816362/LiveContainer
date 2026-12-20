//
//  LCSelfSignerPairingPiPController.swift
//  LiveContainerSwiftUI
//
//  Zero-App-ID floating Picture-in-Picture PIN overlay for iOS 27+ on-device
//  RemotePairing. Renders crisp 640x240 Liquid-Glass-inspired frames into an
//  AVSampleBufferDisplayLayer using non-deprecated iOS 27 AVFoundation &
//  CoreMedia Swift APIs.
//

import AVFoundation
import AVKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Observation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

@MainActor
@Observable
final class LCSelfSignerPairingPiPController: NSObject {
    static let shared = LCSelfSignerPairingPiPController()

    private enum DisplayState: Equatable, Sendable {
        case waiting
        case pin(String)
        case paired
    }

    nonisolated private static let frameWidth = 640
    nonisolated private static let frameHeight = 240

    private(set) var isPiPSupported: Bool = AVPictureInPictureController.isPictureInPictureSupported()
    private(set) var isPiPActive: Bool = false

    @ObservationIgnored private weak var displayLayer: AVSampleBufferDisplayLayer?
    @ObservationIgnored private var synchronizer: AVSampleBufferRenderSynchronizer?
    @ObservationIgnored private var receiver: AVSampleBufferVideoRenderer.Receiver?
    @ObservationIgnored private var pipController: AVPictureInPictureController?
    @ObservationIgnored private var currentState: DisplayState = .waiting
    @ObservationIgnored private var isPrepared: Bool = false
    @ObservationIgnored private var lastPresentationTime: CMTime = .invalid
    @ObservationIgnored private var autoStopTask: Task<Void, Never>?
    @ObservationIgnored private var pendingStartTask: Task<Void, Never>?

    private override init() {
        super.init()
    }

    // MARK: - Public Lifecycle

    func attachDisplayLayer(_ layer: AVSampleBufferDisplayLayer) {
        if displayLayer === layer {
            if isPrepared && receiver == nil {
                ensurePipelineReady()
                renderCurrentFrame()
            }
            return
        }

        teardownPipeline(stopActivePiP: false, releaseSynchronizer: true)
        layer.videoGravity = .resizeAspect
        displayLayer = layer
        isPiPSupported = AVPictureInPictureController.isPictureInPictureSupported()

        if isPrepared {
            ensurePipelineReady()
            renderCurrentFrame()
        }
    }

    func prepareForPairing() {
        autoStopTask?.cancel()
        autoStopTask = nil
        pendingStartTask?.cancel()
        pendingStartTask = nil

        currentState = .waiting
        isPrepared = true
        isPiPSupported = AVPictureInPictureController.isPictureInPictureSupported()
        configureAudioSessionForPiP()

        ensurePipelineReady()
        renderCurrentFrame()
    }

    func startPiP() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            isPiPSupported = false
            return
        }
        isPiPSupported = true
        isPrepared = true
        configureAudioSessionForPiP()
        ensurePipelineReady()
        renderCurrentFrame()

        guard let pip = pipController else { return }
        if pip.isPictureInPictureActive {
            isPiPActive = true
            return
        }

        if pip.isPictureInPicturePossible {
            pip.startPictureInPicture()
            return
        }

        pendingStartTask?.cancel()
        pendingStartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled, self.isPrepared, let pip = self.pipController else { return }
            self.renderCurrentFrame()
            pip.invalidatePlaybackState()
            if !pip.isPictureInPictureActive {
                pip.startPictureInPicture()
            }
        }
    }

    func showPIN(_ pin: String) {
        autoStopTask?.cancel()
        autoStopTask = nil

        let trimmed = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        currentState = .pin(trimmed)
        isPrepared = true
        ensurePipelineReady()
        renderCurrentFrame()
    }

    func showPairedSuccess() {
        autoStopTask?.cancel()
        autoStopTask = nil

        currentState = .paired
        if isPrepared || isPiPActive {
            ensurePipelineReady()
            renderCurrentFrame()
        }

        autoStopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, !Task.isCancelled else { return }
            self.stopPiP()
        }
    }

    func stopPiP() {
        autoStopTask?.cancel()
        autoStopTask = nil
        pendingStartTask?.cancel()
        pendingStartTask = nil
        isPrepared = false
        currentState = .waiting
        teardownPipeline(stopActivePiP: true, releaseSynchronizer: false)
        isPiPActive = false
    }

    // MARK: - Pipeline Management

    private func ensurePipelineReady() {
        guard let layer = displayLayer else { return }

        if synchronizer == nil || receiver == nil {
            let sync = AVSampleBufferRenderSynchronizer()
            sync.delaysRateChangeUntilHasSufficientMediaData = false
            let newReceiver = sync.sampleBufferReceiver(adding: layer.sampleBufferRenderer)
            sync.setRate(1.0, time: .zero)
            synchronizer = sync
            receiver = newReceiver
            lastPresentationTime = .invalid
        } else if synchronizer?.rate == 0 {
            synchronizer?.setRate(1.0, time: .zero)
        }

        if pipController == nil && AVPictureInPictureController.isPictureInPictureSupported() {
            let contentSource = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: layer,
                playbackDelegate: self
            )
            let controller = AVPictureInPictureController(contentSource: contentSource)
            controller.delegate = self
            controller.requiresLinearPlayback = true
            #if os(iOS)
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            #endif
            pipController = controller
        }
    }

    private func teardownPipeline(stopActivePiP: Bool, releaseSynchronizer: Bool) {
        if stopActivePiP, let pip = pipController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        pipController?.delegate = nil
        pipController = nil

        receiver?.flush()
        synchronizer?.rate = 0
        lastPresentationTime = .invalid

        if releaseSynchronizer {
            synchronizer = nil
            receiver = nil
        }
    }

    private func configureAudioSessionForPiP() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
        #endif
    }

    // MARK: - Frame Rendering & Enqueue

    private func renderCurrentFrame() {
        guard let receiver, let synchronizer else { return }

        let current = synchronizer.currentTime()
        let nextPTS: CMTime
        if lastPresentationTime.isValid && !lastPresentationTime.isIndefinite {
            let bumped = CMTimeAdd(lastPresentationTime, CMTime(value: 1, timescale: 30))
            nextPTS = CMTimeCompare(current, bumped) > 0 ? current : bumped
        } else {
            nextPTS = (current.isValid && !current.isIndefinite) ? current : .zero
        }
        lastPresentationTime = nextPTS

        guard let ready = Self.makeReadySampleBuffer(
            for: currentState,
            presentationTime: nextPTS
        ) else {
            return
        }

        let result = receiver.enqueueImmediately(ready)
        if case .cancelledDueToFlushRequiredToResume = result {
            receiver.flush()
            _ = receiver.enqueueImmediately(ready)
        }
        pipController?.invalidatePlaybackState()
    }

    nonisolated private static func makeReadySampleBuffer(
        for state: DisplayState,
        presentationTime: CMTime
    ) -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent>? {
        let width = frameWidth
        let height = frameHeight
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]

        var bufferRef: CVPixelBuffer?
        let createStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &bufferRef
        )
        guard createStatus == kCVReturnSuccess, let pixelBuffer = bufferRef else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        let drewOK: Bool = {
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
            guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
                return false
            }

            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

            guard let ctx = CGContext(
                data: baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return false
            }

            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.interpolationQuality = .high

            #if canImport(UIKit)
            ctx.saveGState()
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(ctx)
            drawCard(in: ctx, size: CGSize(width: width, height: height), state: state)
            UIGraphicsPopContext()
            ctx.restoreGState()
            #endif
            return true
        }()
        guard drewOK else { return nil }

        var formatDescription: CMVideoFormatDescription?
        let descStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard descStatus == noErr, let formatDescription else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return nil }
        return CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(unsafeBuffer: sampleBuffer)
    }

    #if canImport(UIKit)
    nonisolated private static func drawCard(in ctx: CGContext, size: CGSize, state: DisplayState) {
        let rect = CGRect(origin: .zero, size: size)
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        // Rich dark Liquid-Glass backdrop gradient.
        let gradientColors: [CGColor]
        switch state {
        case .waiting:
            gradientColors = [
                UIColor(red: 0.08, green: 0.11, blue: 0.18, alpha: 1.0).cgColor,
                UIColor(red: 0.05, green: 0.07, blue: 0.12, alpha: 1.0).cgColor
            ]
        case .pin:
            gradientColors = [
                UIColor(red: 0.07, green: 0.12, blue: 0.22, alpha: 1.0).cgColor,
                UIColor(red: 0.04, green: 0.06, blue: 0.12, alpha: 1.0).cgColor
            ]
        case .paired:
            gradientColors = [
                UIColor(red: 0.05, green: 0.17, blue: 0.12, alpha: 1.0).cgColor,
                UIColor(red: 0.03, green: 0.09, blue: 0.07, alpha: 1.0).cgColor
            ]
        }

        if let bgGradient = CGGradient(
            colorsSpace: colorSpace,
            colors: gradientColors as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.drawLinearGradient(
                bgGradient,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: size.width, y: size.height),
                options: []
            )
        }

        // Subtle ambient top highlight radial glow.
        let glowTint: UIColor = (state == .paired)
            ? UIColor(red: 0.19, green: 0.82, blue: 0.45, alpha: 0.26)
            : UIColor(red: 0.20, green: 0.56, blue: 1.0, alpha: 0.26)
        if let glow = CGGradient(
            colorsSpace: colorSpace,
            colors: [glowTint.cgColor, UIColor.clear.cgColor] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.drawRadialGradient(
                glow,
                startCenter: CGPoint(x: size.width * 0.5, y: 12),
                startRadius: 10,
                endCenter: CGPoint(x: size.width * 0.5, y: 20),
                endRadius: 280,
                options: []
            )
        }

        // Inner frosted glass card panel with crisp 1.5px specular border.
        let cardRect = rect.insetBy(dx: 16, dy: 14)
        let cardPath = UIBezierPath(roundedRect: cardRect, cornerRadius: 28)
        UIColor(white: 1.0, alpha: 0.075).setFill()
        cardPath.fill()
        UIColor(white: 1.0, alpha: 0.20).setStroke()
        cardPath.lineWidth = 1.5
        cardPath.stroke()

        let centeredParagraph = NSMutableParagraphStyle()
        centeredParagraph.alignment = .center

        switch state {
        case .waiting:
            drawBadge(
                text: "LIVECONTAINER PAIRING",
                centerY: 56,
                width: size.width,
                fill: UIColor(red: 0.20, green: 0.54, blue: 1.0, alpha: 0.24),
                stroke: UIColor(red: 0.45, green: 0.74, blue: 1.0, alpha: 0.55),
                textColor: UIColor(red: 0.74, green: 0.88, blue: 1.0, alpha: 1.0)
            )

            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 30, weight: .bold),
                .foregroundColor: UIColor.white,
                .paragraphStyle: centeredParagraph
            ]
            NSString(string: "Open Settings › Developer Mode").draw(
                in: CGRect(x: 32, y: 94, width: size.width - 64, height: 42),
                withAttributes: titleAttrs
            )

            let subtitleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 22, weight: .medium),
                .foregroundColor: UIColor(white: 0.78, alpha: 1.0),
                .paragraphStyle: centeredParagraph
            ]
            NSString(string: "Waiting for 6-digit PIN…").draw(
                in: CGRect(x: 32, y: 148, width: size.width - 64, height: 34),
                withAttributes: subtitleAttrs
            )

        case .pin(let rawPIN):
            drawBadge(
                text: "PAIRING PIN",
                centerY: 44,
                width: size.width,
                fill: UIColor(red: 0.20, green: 0.54, blue: 1.0, alpha: 0.26),
                stroke: UIColor(red: 0.48, green: 0.78, blue: 1.0, alpha: 0.60),
                textColor: UIColor(red: 0.80, green: 0.91, blue: 1.0, alpha: 1.0)
            )

            let formattedPIN = Self.formattedPINDisplay(rawPIN)
            let pinRect = CGRect(x: 42, y: 74, width: size.width - 84, height: 96)
            let pinPill = UIBezierPath(roundedRect: pinRect, cornerRadius: 20)
            UIColor(white: 0.0, alpha: 0.34).setFill()
            pinPill.fill()
            UIColor(red: 0.45, green: 0.75, blue: 1.0, alpha: 0.32).setStroke()
            pinPill.lineWidth = 1.5
            pinPill.stroke()

            let pinAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 70, weight: .bold),
                .foregroundColor: UIColor.white,
                .kern: 4.0,
                .paragraphStyle: centeredParagraph
            ]
            NSString(string: formattedPIN).draw(
                in: CGRect(x: 36, y: 80, width: size.width - 72, height: 84),
                withAttributes: pinAttrs
            )

            let footerAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 20, weight: .medium),
                .foregroundColor: UIColor(white: 0.80, alpha: 1.0),
                .paragraphStyle: centeredParagraph
            ]
            NSString(string: "Enter in Settings › Developer Mode").draw(
                in: CGRect(x: 32, y: 182, width: size.width - 64, height: 30),
                withAttributes: footerAttrs
            )

        case .paired:
            let symbolConfig = UIImage.SymbolConfiguration(pointSize: 54, weight: .semibold)
            if let checkmark = UIImage(systemName: "checkmark.circle.fill", withConfiguration: symbolConfig)?
                .withTintColor(UIColor(red: 0.24, green: 0.88, blue: 0.48, alpha: 1.0), renderingMode: .alwaysOriginal) {
                let iconSize = checkmark.size
                checkmark.draw(
                    in: CGRect(
                        x: (size.width - iconSize.width) * 0.5,
                        y: 34,
                        width: iconSize.width,
                        height: iconSize.height
                    )
                )
            }

            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 34, weight: .bold),
                .foregroundColor: UIColor.white,
                .paragraphStyle: centeredParagraph
            ]
            NSString(string: "Paired Successfully").draw(
                in: CGRect(x: 32, y: 112, width: size.width - 64, height: 44),
                withAttributes: titleAttrs
            )

            let subtitleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 21, weight: .medium),
                .foregroundColor: UIColor(red: 0.68, green: 0.95, blue: 0.78, alpha: 1.0),
                .paragraphStyle: centeredParagraph
            ]
            NSString(string: "Tap to return to LiveContainer").draw(
                in: CGRect(x: 32, y: 162, width: size.width - 64, height: 32),
                withAttributes: subtitleAttrs
            )
        }
    }

    nonisolated private static func drawBadge(
        text: String,
        centerY: CGFloat,
        width: CGFloat,
        fill: UIColor,
        stroke: UIColor,
        textColor: UIColor
    ) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 16, weight: .bold),
            .foregroundColor: textColor,
            .kern: 1.6
        ]
        let nsText = NSString(string: text)
        let textSize = nsText.size(withAttributes: attrs)
        let badgeWidth = textSize.width + 32
        let badgeHeight: CGFloat = 32
        let badgeRect = CGRect(
            x: (width - badgeWidth) * 0.5,
            y: centerY - badgeHeight * 0.5,
            width: badgeWidth,
            height: badgeHeight
        )
        let path = UIBezierPath(roundedRect: badgeRect, cornerRadius: badgeHeight * 0.5)
        fill.setFill()
        path.fill()
        stroke.setStroke()
        path.lineWidth = 1.25
        path.stroke()

        nsText.draw(
            at: CGPoint(
                x: badgeRect.midX - textSize.width * 0.5,
                y: badgeRect.midY - textSize.height * 0.5
            ),
            withAttributes: attrs
        )
    }

    nonisolated private static func formattedPINDisplay(_ raw: String) -> String {
        let digits = raw.filter(\.isNumber)
        if digits.count == 6 {
            return "\(digits.prefix(3))  \(digits.suffix(3))"
        }
        return raw
    }
    #endif
}

// MARK: - AVPictureInPictureControllerDelegate

extension LCSelfSignerPairingPiPController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated {
            isPiPActive = true
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated {
            isPiPActive = true
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: any Error
    ) {
        MainActor.assumeIsolated {
            isPiPActive = false
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated {
            isPiPActive = false
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }
}

// MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

extension LCSelfSignerPairingPiPController: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        MainActor.assumeIsolated {
            if playing {
                synchronizer?.rate = 1.0
            }
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        MainActor.assumeIsolated {
            if isPrepared {
                renderCurrentFrame()
            }
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }
}

// MARK: - Inline Sample Buffer Host View

#if canImport(UIKit)
final class LCSelfSignerPairingPiPHostContainerView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        displayLayer.videoGravity = .resizeAspect
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

struct LCSelfSignerPairingPiPHostView: UIViewRepresentable {
    func makeUIView(context: Context) -> LCSelfSignerPairingPiPHostContainerView {
        let view = LCSelfSignerPairingPiPHostContainerView()
        LCSelfSignerPairingPiPController.shared.attachDisplayLayer(view.displayLayer)
        return view
    }

    func updateUIView(_ uiView: LCSelfSignerPairingPiPHostContainerView, context: Context) {
        LCSelfSignerPairingPiPController.shared.attachDisplayLayer(uiView.displayLayer)
    }
}
#endif
