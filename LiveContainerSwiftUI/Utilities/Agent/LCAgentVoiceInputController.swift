//
//  LCAgentVoiceInputController.swift
//  LiveContainerSwiftUI
//
//  MainActor Observable controller for native voice dictation using Apple
//  Speech and AVFoundation with zero external API keys.
//

import AVFoundation
import CoreMedia
import Foundation
import Observation
import Speech
#if os(iOS)
import UIKit
#endif

private struct UncheckedCaptureSession: @unchecked Sendable {
    let session: AVCaptureSession
}

private final class LCAgentAudioCaptureDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private var request: SFSpeechAudioBufferRecognitionRequest
    private let onAudioMetrics: @Sendable (Float, [Float], Int) -> Void
    private let lock = NSLock()
    private var lastEmitTime: CFAbsoluteTime = 0
    private var isMuted = false

    init(
        request: SFSpeechAudioBufferRecognitionRequest,
        onAudioMetrics: @escaping @Sendable (Float, [Float], Int) -> Void
    ) {
        self.request = request
        self.onAudioMetrics = onAudioMetrics
        super.init()
    }

    func setMuted(_ muted: Bool) {
        lock.lock()
        isMuted = muted
        lock.unlock()
    }

    func updateRequest(_ newRequest: SFSpeechAudioBufferRecognitionRequest) {
        lock.lock()
        request = newRequest
        lock.unlock()
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        if isMuted {
            lock.unlock()
            return
        }
        let currentRequest = request
        let shouldEmit = (now - lastEmitTime) >= (1.0 / 30.0)
        if shouldEmit {
            lastEmitTime = now
        }
        lock.unlock()

        currentRequest.appendAudioSampleBuffer(sampleBuffer)

        guard shouldEmit else { return }

        let metrics = LCAgentVoiceInputController.computeVoiceSpectrum(from: sampleBuffer)
        onAudioMetrics(metrics.rmsLevel, metrics.bands, metrics.dominantHz)
    }
}

private struct RecognitionEventError: Sendable {
    let domain: String
    let code: Int
    let localizedDescription: String
    let isBenign: Bool
}

@MainActor
@Observable
final class LCAgentVoiceInputController {
    @MainActor static let shared = LCAgentVoiceInputController()

    private(set) var isRecording = false
    private(set) var isStarting = false
    private(set) var isFinishing = false
    private(set) var isMuted = false
    private(set) var activeOwnerID: String?
    private(set) var errorMessage: String?
    private(set) var usesOnDeviceRecognition = false
    /// Real-time normalized microphone RMS amplitude (`0...1`).
    private(set) var audioLevel: Float = 0
    /// Real-time 7-band human-voice frequency spectrum (`140 Hz` ... `4800 Hz`, normalized `0...1`).
    private(set) var frequencyBands: [Float] = Array(repeating: 0, count: 7)
    /// Real-time dominant voice band frequency in Hz while speaking (`0` when silent).
    private(set) var dominantFrequencyHz: Int = 0

    var isActive: Bool {
        isStarting || isRecording || isFinishing || isMuted
    }

    @ObservationIgnored private var captureSession: AVCaptureSession?
    @ObservationIgnored private var captureDelegate: LCAgentAudioCaptureDelegate?
    @ObservationIgnored private let captureQueue = DispatchQueue(
        label: "com.livecontainer.agent.voice.capture",
        qos: .userInitiated
    )
    @ObservationIgnored private var activeRecognizer: SFSpeechRecognizer?
    @ObservationIgnored private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var recognitionGeneration: UInt64 = 0
    @ObservationIgnored private var onTranscript: ((String) -> Void)?
    @ObservationIgnored private var onComplete: ((String) -> Void)?
    @ObservationIgnored private var latestTranscript = ""
    @ObservationIgnored private var preservedTranscriptPrefix = ""
    @ObservationIgnored private var didActivateAudioSession = false
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var finishTask: Task<Void, Never>?
    @ObservationIgnored private var sessionID: UInt64 = 0

    #if os(iOS)
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
    @ObservationIgnored private var routeChangeObserver: NSObjectProtocol?
    #endif

    func toggle(
        ownerID: String = "default",
        onTranscript: @escaping (String) -> Void,
        onComplete: ((String) -> Void)? = nil
    ) {
        if isActive {
            if activeOwnerID == ownerID {
                if !isFinishing {
                    stop(ownerID: ownerID)
                }
                return
            }
            cancelAll()
        }

        cancelAll()
        sessionID &+= 1
        let pendingSessionID = sessionID
        activeOwnerID = ownerID
        isStarting = true
        errorMessage = nil
        latestTranscript = ""

        startTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.sessionID == pendingSessionID else { return }
            await self.startInternal(
                sessionID: pendingSessionID,
                ownerID: ownerID,
                onTranscript: onTranscript,
                onComplete: onComplete
            )
        }
    }

    func start(
        ownerID: String = "default",
        onTranscript: @escaping (String) -> Void,
        onComplete: ((String) -> Void)? = nil
    ) async {
        guard !Task.isCancelled else { return }
        cancelAll()

        sessionID &+= 1
        let currentSessionID = sessionID
        activeOwnerID = ownerID
        isStarting = true
        errorMessage = nil
        latestTranscript = ""

        await startInternal(
            sessionID: currentSessionID,
            ownerID: ownerID,
            onTranscript: onTranscript,
            onComplete: onComplete
        )
    }

    /// Toggles microphone mute without tearing down the active voice session or losing prior transcript.
    func toggleMute(ownerID: String? = nil) {
        setMuted(!isMuted, ownerID: ownerID)
    }

    /// Mutes or unmutes microphone capture while keeping the active dictation session alive.
    func setMuted(_ muted: Bool, ownerID: String? = nil) {
        if let ownerID, activeOwnerID != ownerID {
            return
        }
        guard (isRecording || isMuted), !isStarting, !isFinishing else {
            return
        }
        guard isMuted != muted else {
            return
        }

        if muted {
            isMuted = true
            captureDelegate?.setMuted(true)
            audioLevel = 0
            frequencyBands = Array(repeating: 0, count: 7)
            dominantFrequencyHz = 0

            if let session = captureSession {
                let sessionBox = UncheckedCaptureSession(session: session)
                captureQueue.async {
                    if sessionBox.session.isRunning {
                        sessionBox.session.stopRunning()
                    }
                }
            }
            return
        }

        // Unmuting: restore microphone capture and recreate recognition task if iOS timed it out while muted.
        isMuted = false

        guard let session = captureSession else {
            return
        }

        if recognitionTask == nil {
            guard let recognizer = activeRecognizer ?? resolveRecognizer() else {
                errorMessage = "Speech recognition is currently unavailable."
                cancelAll()
                return
            }
            activeRecognizer = recognizer

            let trimmedCurrent = latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedCurrent.isEmpty {
                preservedTranscriptPrefix = trimmedCurrent
            }

            let newRequest = makeRecognitionRequest()
            recognitionRequest = newRequest
            captureDelegate?.updateRequest(newRequest)

            let currentSessionID = sessionID
            recognitionGeneration &+= 1
            let expectedGeneration = recognitionGeneration
            recognitionTask = Self.startRecognitionTask(
                recognizer: recognizer,
                request: newRequest
            ) { [weak self] text, isFinal, eventError in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.sessionID == currentSessionID,
                          self.recognitionGeneration == expectedGeneration else { return }
                    self.handleRecognitionCallback(
                        text: text,
                        isFinal: isFinal,
                        eventError: eventError,
                        sessionID: currentSessionID
                    )
                }
            }
        }

        captureDelegate?.setMuted(false)
        let sessionBox = UncheckedCaptureSession(session: session)
        captureQueue.async {
            if !sessionBox.session.isRunning {
                sessionBox.session.startRunning()
            }
        }
    }

    /// Gracefully stops audio capture and waits briefly for the final punctuated
    /// transcription callback before tearing down the speech task and audio session.
    func stop(ownerID: String? = nil) {
        if let ownerID, activeOwnerID != ownerID {
            return
        }
        if isFinishing {
            return
        }
        guard isRecording || isMuted else {
            cancel(ownerID: ownerID)
            return
        }

        let wasMuted = isMuted
        let stoppingSessionID = sessionID
        startTask?.cancel()
        startTask = nil
        isStarting = false
        isRecording = false
        isMuted = false
        isFinishing = true

        tearDownAudioEngine()

        let request = recognitionRequest
        recognitionRequest = nil
        request?.endAudio()

        if !wasMuted, let task = recognitionTask {
            task.finish()
            finishTask?.cancel()
            finishTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(750))
                guard let self, !Task.isCancelled, self.sessionID == stoppingSessionID else { return }
                self.finalizeTeardown(deliverCompletion: true)
            }
        } else {
            finalizeTeardown(deliverCompletion: true)
        }
    }

    /// Immediately aborts any active, starting, or finishing dictation session
    /// owned by `ownerID` (or any owner when `ownerID` is nil).
    func cancel(ownerID: String? = nil) {
        if let ownerID, activeOwnerID != ownerID {
            return
        }
        cancelAll()
    }

    func clearError() {
        errorMessage = nil
    }

    // MARK: - Internal Session Lifecycle

    private func cancelAll() {
        sessionID &+= 1
        recognitionGeneration &+= 1
        startTask?.cancel()
        startTask = nil
        finishTask?.cancel()
        finishTask = nil
        isStarting = false
        isRecording = false
        isFinishing = false
        isMuted = false
        activeOwnerID = nil
        activeRecognizer = nil
        usesOnDeviceRecognition = false
        audioLevel = 0
        frequencyBands = Array(repeating: 0, count: 7)
        dominantFrequencyHz = 0
        onTranscript = nil
        onComplete = nil
        latestTranscript = ""
        preservedTranscriptPrefix = ""

        tearDownAudioEngine()

        let request = recognitionRequest
        recognitionRequest = nil
        request?.endAudio()

        let task = recognitionTask
        recognitionTask = nil
        task?.cancel()

        deactivateAudioSessionIfNeeded()
    }

    private func makeRecognitionRequest() -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = false
        return request
    }

    private func combinedTranscript(for segment: String) -> String {
        let trimmedPrefix = preservedTranscriptPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSegment = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPrefix.isEmpty {
            return segment
        }
        if trimmedSegment.isEmpty {
            return trimmedPrefix
        }
        return "\(trimmedPrefix) \(trimmedSegment)"
    }

    private func resolvedFinalTranscript() -> String {
        let trimmedLatest = latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLatest.isEmpty {
            return latestTranscript
        }
        return preservedTranscriptPrefix
    }

    private func suspendRecognitionTaskWhileMuted() {
        let trimmed = latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            preservedTranscriptPrefix = trimmed
        }
        recognitionGeneration &+= 1

        let request = recognitionRequest
        recognitionRequest = nil
        request?.endAudio()

        let task = recognitionTask
        recognitionTask = nil
        task?.cancel()
    }

    private func handleRecognitionCallback(
        text: String?,
        isFinal: Bool,
        eventError: RecognitionEventError?,
        sessionID expectedSessionID: UInt64
    ) {
        guard sessionID == expectedSessionID else { return }

        if let text, !text.isEmpty {
            let combined = combinedTranscript(for: text)
            latestTranscript = combined
            onTranscript?(combined)
        }

        if isFinal {
            if isMuted {
                suspendRecognitionTaskWhileMuted()
            } else {
                finalizeTeardown(deliverCompletion: true)
            }
        } else if let eventError {
            handleRecognitionError(
                eventError,
                sessionID: expectedSessionID
            )
        }
    }

    private func startInternal(
        sessionID currentSessionID: UInt64,
        ownerID: String,
        onTranscript: @escaping (String) -> Void,
        onComplete: ((String) -> Void)?
    ) async {
        guard !Task.isCancelled, sessionID == currentSessionID else { return }

        usesOnDeviceRecognition = false

        defer {
            if sessionID == currentSessionID {
                isStarting = false
                startTask = nil
                if !isRecording && !isFinishing && !isMuted {
                    activeOwnerID = nil
                    self.onTranscript = nil
                    self.onComplete = nil
                }
            }
        }

        let speechStatus = await Self.requestSpeechAuthorization()
        guard !Task.isCancelled, sessionID == currentSessionID else { return }

        switch speechStatus {
        case .authorized:
            break
        case .denied:
            errorMessage = "Speech recognition permission was denied. Enable it in Settings."
            return
        case .restricted:
            errorMessage = "Speech recognition is restricted on this device."
            return
        case .notDetermined:
            errorMessage = "Speech recognition permission was not granted."
            return
        @unknown default:
            errorMessage = "Speech recognition is unavailable."
            return
        }

        let microphoneGranted = await AVAudioApplication.requestRecordPermission()
        guard !Task.isCancelled, sessionID == currentSessionID else { return }
        guard microphoneGranted else {
            errorMessage = "Microphone permission was denied. Enable it in Settings."
            return
        }

        guard let recognizer = resolveRecognizer() else {
            errorMessage = "Speech recognition is currently unavailable."
            return
        }

        let request = makeRecognitionRequest()
        usesOnDeviceRecognition = false
        activeRecognizer = recognizer

        do {
            #if os(iOS)
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.duckOthers, .defaultToSpeaker, .allowBluetoothHFP]
            )
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
            didActivateAudioSession = true
            installAudioSessionObservers(for: audioSession)
            #endif

            guard let micDevice = AVCaptureDevice.default(for: .audio) else {
                cancelAll()
                errorMessage = "Microphone input is unavailable."
                return
            }

            let micInput = try AVCaptureDeviceInput(device: micDevice)
            let session = AVCaptureSession()
            session.beginConfiguration()
            #if os(iOS)
            session.automaticallyConfiguresApplicationAudioSession = false
            #endif
            guard session.canAddInput(micInput) else {
                session.commitConfiguration()
                cancelAll()
                errorMessage = "Could not attach microphone input."
                return
            }
            session.addInput(micInput)

            let audioOutput = AVCaptureAudioDataOutput()
            guard session.canAddOutput(audioOutput) else {
                session.commitConfiguration()
                cancelAll()
                errorMessage = "Could not configure audio capture output."
                return
            }
            session.addOutput(audioOutput)

            let delegate = LCAgentAudioCaptureDelegate(request: request) { [weak self] level, bands, peakHz in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionID == currentSessionID, self.isRecording, !self.isMuted else { return }
                    // Smooth attack/release envelope for natural 30Hz real-time visualization.
                    let smoothLevel = level > self.audioLevel
                        ? self.audioLevel * 0.35 + level * 0.65
                        : self.audioLevel * 0.65 + level * 0.35
                    self.audioLevel = smoothLevel
                    if self.frequencyBands.count == bands.count {
                        var nextBands = self.frequencyBands
                        for idx in 0..<bands.count {
                            let target = bands[idx]
                            let current = nextBands[idx]
                            nextBands[idx] = target > current
                                ? current * 0.30 + target * 0.70
                                : current * 0.62 + target * 0.38
                        }
                        self.frequencyBands = nextBands
                    } else {
                        self.frequencyBands = bands
                    }
                    self.dominantFrequencyHz = smoothLevel > 0.06 ? peakHz : 0
                }
            }
            audioOutput.setSampleBufferDelegate(delegate, queue: captureQueue)
            session.commitConfiguration()

            captureSession = session
            captureDelegate = delegate
            recognitionRequest = request
            activeOwnerID = ownerID
            self.onTranscript = onTranscript
            self.onComplete = onComplete

            recognitionGeneration &+= 1
            let expectedGeneration = recognitionGeneration
            recognitionTask = Self.startRecognitionTask(
                recognizer: recognizer,
                request: request
            ) { [weak self] text, isFinal, eventError in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.sessionID == currentSessionID,
                          self.recognitionGeneration == expectedGeneration else { return }
                    self.handleRecognitionCallback(
                        text: text,
                        isFinal: isFinal,
                        eventError: eventError,
                        sessionID: currentSessionID
                    )
                }
            }

            let sessionBox = UncheckedCaptureSession(session: session)
            let queue = captureQueue
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                queue.async {
                    sessionBox.session.startRunning()
                    continuation.resume()
                }
            }
            guard !Task.isCancelled, sessionID == currentSessionID else {
                queue.async {
                    if sessionBox.session.isRunning {
                        sessionBox.session.stopRunning()
                    }
                }
                return
            }

            isRecording = true
            isStarting = false
            startTask = nil
        } catch {
            cancelAll()
            errorMessage = "Could not start voice input: \(error.localizedDescription)"
        }
    }

    private func handleRecognitionError(
        _ eventError: RecognitionEventError,
        sessionID expectedSessionID: UInt64
    ) {
        guard sessionID == expectedSessionID else { return }

        if isMuted && eventError.isBenign {
            suspendRecognitionTaskWhileMuted()
            return
        }

        if isFinishing || eventError.isBenign {
            let shouldDeliver = isFinishing || !resolvedFinalTranscript().isEmpty
            finalizeTeardown(deliverCompletion: shouldDeliver)
            return
        }

        let wasActive = isRecording || isStarting || isFinishing || isMuted
        cancelAll()
        if wasActive {
            errorMessage = eventError.localizedDescription
        }
    }

    private func finalizeTeardown(deliverCompletion: Bool) {
        let completion = deliverCompletion ? onComplete : nil
        let finalTranscript = resolvedFinalTranscript()

        sessionID &+= 1
        recognitionGeneration &+= 1
        finishTask?.cancel()
        finishTask = nil
        startTask?.cancel()
        startTask = nil
        isStarting = false
        isRecording = false
        isFinishing = false
        isMuted = false
        activeOwnerID = nil
        activeRecognizer = nil
        usesOnDeviceRecognition = false
        audioLevel = 0
        frequencyBands = Array(repeating: 0, count: 7)
        dominantFrequencyHz = 0
        onTranscript = nil
        onComplete = nil
        latestTranscript = ""
        preservedTranscriptPrefix = ""

        tearDownAudioEngine()

        let request = recognitionRequest
        recognitionRequest = nil
        request?.endAudio()

        let task = recognitionTask
        recognitionTask = nil
        task?.cancel()

        deactivateAudioSessionIfNeeded()

        completion?(finalTranscript)
    }

    private func tearDownAudioEngine() {
        let session = captureSession
        captureSession = nil
        captureDelegate = nil
        if let session {
            let sessionBox = UncheckedCaptureSession(session: session)
            let queue = captureQueue
            queue.async {
                for output in sessionBox.session.outputs {
                    if let audioOutput = output as? AVCaptureAudioDataOutput {
                        audioOutput.setSampleBufferDelegate(nil, queue: nil)
                    }
                }
                if sessionBox.session.isRunning {
                    sessionBox.session.stopRunning()
                }
            }
        }
    }

    private func deactivateAudioSessionIfNeeded() {
        #if os(iOS)
        removeAudioSessionObservers()
        if didActivateAudioSession {
            didActivateAudioSession = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    // MARK: - Audio Session Observers

    #if os(iOS)
    private func installAudioSessionObservers(for audioSession: AVAudioSession) {
        removeAudioSessionObservers()

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.didBecomeInactiveNotification,
            object: audioSession,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.stop()
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: audioSession,
            queue: nil
        ) { [weak self] notification in
            let reasonValue = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
                ?? (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                if let reasonValue,
                   let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue),
                   reason == .oldDeviceUnavailable {
                    self.stop()
                }
            }
        }
    }

    private func removeAudioSessionObservers() {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
            self.routeChangeObserver = nil
        }
    }
    #endif

    // MARK: - Locale & Recognizer Resolution

    private func resolveRecognizer() -> SFSpeechRecognizer? {
        let supportedLocales = Array(SFSpeechRecognizer.supportedLocales())
            .sorted { Self.normalizedLocaleID($0.identifier) < Self.normalizedLocaleID($1.identifier) }

        var supportedByID: [String: Locale] = [:]
        var supportedByLanguage: [String: [Locale]] = [:]
        for locale in supportedLocales {
            let normalizedID = Self.normalizedLocaleID(locale.identifier)
            supportedByID[normalizedID] = locale
            if let lang = Self.languageCode(for: locale.identifier) {
                supportedByLanguage[lang, default: []].append(locale)
            }
        }

        let preferredDefaultsByLanguage: [String: String] = [
            "ar": "ar-sa",
            "en": "en-us",
            "es": "es-es",
            "fr": "fr-fr",
            "de": "de-de",
            "pt": "pt-br",
            "zh": "zh-cn",
            "ja": "ja-jp",
            "ko": "ko-kr",
        ]

        var rawCandidates: [String] = []

        #if os(iOS)
        if let keyboardLang = UITextInputMode.activeInputModes.first?.primaryLanguage,
           !keyboardLang.isEmpty,
           keyboardLang != "dictation",
           keyboardLang != "emoji" {
            rawCandidates.append(keyboardLang.replacingOccurrences(of: "_", with: "-"))
        }
        #endif

        rawCandidates.append(Locale.current.identifier)
        rawCandidates.append(contentsOf: Locale.preferredLanguages)

        var seenLocaleIDs: Set<String> = []
        var candidateLocales: [Locale] = []

        func appendCandidateIfNeeded(_ locale: Locale) {
            let key = Self.normalizedLocaleID(locale.identifier)
            if seenLocaleIDs.insert(key).inserted {
                candidateLocales.append(locale)
            }
        }

        for raw in rawCandidates {
            let normalized = Self.normalizedLocaleID(raw)
            if let exact = supportedByID[normalized] {
                appendCandidateIfNeeded(exact)
            }
            if let lang = Self.languageCode(for: raw),
               let matchingLocales = supportedByLanguage[lang] {
                if let preferredDefault = preferredDefaultsByLanguage[lang],
                   let preferredLocale = supportedByID[preferredDefault] {
                    appendCandidateIfNeeded(preferredLocale)
                }
                for locale in matchingLocales {
                    appendCandidateIfNeeded(locale)
                }
            }
        }

        for locale in candidateLocales {
            if let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable {
                return recognizer
            }
        }

        if let defaultRecognizer = SFSpeechRecognizer(), defaultRecognizer.isAvailable {
            return defaultRecognizer
        }

        if let fallbackRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
           fallbackRecognizer.isAvailable {
            return fallbackRecognizer
        }

        return nil
    }

    nonisolated private static func normalizedLocaleID(_ identifier: String) -> String {
        identifier.replacingOccurrences(of: "_", with: "-").lowercased()
    }

    nonisolated private static func languageCode(for identifier: String) -> String? {
        let normalized = identifier.replacingOccurrences(of: "_", with: "-")
        let locale = Locale(identifier: normalized)
        if let code = locale.language.languageCode?.identifier, !code.isEmpty {
            return code.lowercased()
        }
        let prefix = normalized.lowercased().split(separator: "-").first.map(String.init)
        return prefix?.isEmpty == false ? prefix : nil
    }

    // MARK: - Nonisolated Audio & Speech Helpers

    nonisolated private static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    nonisolated private static let voiceBandFrequenciesHz: [Double] = [
        140, 280, 500, 900, 1600, 2800, 4800
    ]

    nonisolated static func computeVoiceSpectrum(
        from sampleBuffer: CMSampleBuffer
    ) -> (rmsLevel: Float, bands: [Float], dominantHz: Int) {
        let zeroBands = Array(repeating: Float(0), count: voiceBandFrequenciesHz.count)
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return (0, zeroBands, 0)
        }

        let asbd = asbdPtr.pointee
        let sampleRate = asbd.mSampleRate
        guard sampleRate > 1_000, sampleRate.isFinite, asbd.mFormatID == kAudioFormatLinearPCM else {
            return (0, zeroBands, 0)
        }

        var blockBuffer: CMBlockBuffer?
        var audioBufferList = AudioBufferList()
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: &audioBufferList,
            bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr,
              audioBufferList.mNumberBuffers > 0,
              let rawData = audioBufferList.mBuffers.mData,
              audioBufferList.mBuffers.mDataByteSize > 0 else {
            return (0, zeroBands, 0)
        }

        let byteCount = Int(audioBufferList.mBuffers.mDataByteSize)
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let channelStride = isNonInterleaved ? 1 : channels
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let bitsPerChannel = Int(asbd.mBitsPerChannel)

        var monoSamples: [Double] = []
        if isFloat && bitsPerChannel == 32 {
            let totalFloats = byteCount / MemoryLayout<Float>.size
            let frameCount = totalFloats / channelStride
            guard frameCount > 8 else { return (0, zeroBands, 0) }
            let strideStep = max(1, frameCount / 256)
            monoSamples.reserveCapacity((frameCount / strideStep) + 1)
            let ptr = rawData.assumingMemoryBound(to: Float.self)
            var frame = 0
            while frame < frameCount {
                let v = Double(ptr[frame * channelStride])
                monoSamples.append(v.isFinite ? v : 0)
                frame += strideStep
            }
            return evaluateGoertzelSpectrum(
                samples: monoSamples,
                effectiveRate: sampleRate / Double(strideStep)
            )
        } else if !isFloat && bitsPerChannel == 16 {
            let totalInt16 = byteCount / MemoryLayout<Int16>.size
            let frameCount = totalInt16 / channelStride
            guard frameCount > 8 else { return (0, zeroBands, 0) }
            let strideStep = max(1, frameCount / 256)
            monoSamples.reserveCapacity((frameCount / strideStep) + 1)
            let ptr = rawData.assumingMemoryBound(to: Int16.self)
            let invScale = 1.0 / 32768.0
            var frame = 0
            while frame < frameCount {
                monoSamples.append(Double(ptr[frame * channelStride]) * invScale)
                frame += strideStep
            }
            return evaluateGoertzelSpectrum(
                samples: monoSamples,
                effectiveRate: sampleRate / Double(strideStep)
            )
        }

        return (0, zeroBands, 0)
    }

    nonisolated private static func evaluateGoertzelSpectrum(
        samples: [Double],
        effectiveRate: Double
    ) -> (rmsLevel: Float, bands: [Float], dominantHz: Int) {
        let zeroBands = Array(repeating: Float(0), count: voiceBandFrequenciesHz.count)
        let sampleCount = samples.count
        guard sampleCount > 8, effectiveRate > 1_000, effectiveRate.isFinite else {
            return (0, zeroBands, 0)
        }

        var sumSquares: Double = 0
        for v in samples {
            sumSquares += v * v
        }

        let rms = sqrt(sumSquares / Double(sampleCount))
        let rmsDB = 20.0 * log10(max(rms, 1e-6))
        // Map -54 dB .. -8 dB -> 0.0 .. 1.0
        let normalizedRMS = Float(max(0.0, min(1.0, (rmsDB + 54.0) / 46.0)))

        var bands = zeroBands
        var maxMag: Double = 0
        var peakHz = 0
        let invN = 1.0 / Double(sampleCount)

        for (bandIdx, targetHz) in voiceBandFrequenciesHz.enumerated() {
            guard targetHz < effectiveRate * 0.48 else {
                bands[bandIdx] = normalizedRMS * 0.35
                continue
            }
            let omega = (2.0 * Double.pi * targetHz) / effectiveRate
            let coeff = 2.0 * cos(omega)
            var s0: Double = 0
            var s1: Double = 0
            var s2: Double = 0

            for n in 0..<sampleCount {
                let window = 0.5 * (1.0 - cos(2.0 * Double.pi * Double(n) * invN))
                let x = samples[n] * window
                s0 = x + coeff * s1 - s2
                s2 = s1
                s1 = s0
            }

            let power = max(0, s1 * s1 + s2 * s2 - coeff * s1 * s2)
            let magnitude = sqrt(power) * invN * 2.0
            let bandDB = 20.0 * log10(max(magnitude, 1e-6))
            let tiltBoost = Double(bandIdx) * 1.4
            let normalizedBand = Float(max(0.0, min(1.0, (bandDB + 58.0 + tiltBoost) / 46.0)))
            bands[bandIdx] = normalizedBand

            if magnitude > maxMag {
                maxMag = magnitude
                peakHz = Int(targetHz)
            }
        }

        return (normalizedRMS, bands, peakHz)
    }

    nonisolated private static func startRecognitionTask(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onEvent: @escaping @Sendable (String?, Bool, RecognitionEventError?) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let eventError = error.map { err -> RecognitionEventError in
                let nsError = err as NSError
                return RecognitionEventError(
                    domain: nsError.domain,
                    code: nsError.code,
                    localizedDescription: nsError.localizedDescription,
                    isBenign: Self.isBenignRecognitionError(nsError)
                )
            }
            onEvent(text, isFinal, eventError)
        }
    }

    nonisolated private static func isBenignRecognitionError(_ error: NSError) -> Bool {
        let domain = error.domain
        let code = error.code
        if domain == "kAFAssistantErrorDomain" && (code == 216 || code == 209 || code == 301 || code == 1110) {
            return true
        }
        if domain == "kLSRErrorDomain" && (code == 209 || code == 301 || code == 1110) {
            return true
        }
        if domain == NSCocoaErrorDomain && code == NSUserCancelledError {
            return true
        }
        return false
    }
}
