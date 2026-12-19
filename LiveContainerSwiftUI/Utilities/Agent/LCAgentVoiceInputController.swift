//
//  LCAgentVoiceInputController.swift
//  LiveContainerSwiftUI
//
//  MainActor Observable controller for native voice dictation using Apple
//  Speech and AVFoundation with zero external API keys.
//

import AVFoundation
import Foundation
import Observation
import Speech
#if os(iOS)
import UIKit
#endif

private struct UncheckedSpeechRequest: @unchecked Sendable {
    let request: SFSpeechAudioBufferRecognitionRequest
}

private struct RecognitionEventError: Sendable {
    let domain: String
    let code: Int
    let localizedDescription: String
    let isBenign: Bool
    let isOnDeviceFailure: Bool
}

@MainActor
@Observable
final class LCAgentVoiceInputController {
    @MainActor static let shared = LCAgentVoiceInputController()

    private(set) var isRecording = false
    private(set) var isStarting = false
    private(set) var errorMessage: String?
    private(set) var usesOnDeviceRecognition = false

    var isActive: Bool {
        isStarting || isRecording
    }

    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var onTranscript: ((String) -> Void)?
    @ObservationIgnored private var hasInstalledTap = false
    @ObservationIgnored private var didActivateAudioSession = false
    @ObservationIgnored private var isFinishing = false
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var finishTask: Task<Void, Never>?
    @ObservationIgnored private var sessionID: UInt64 = 0

    #if os(iOS)
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
    @ObservationIgnored private var routeChangeObserver: NSObjectProtocol?
    #endif

    func toggle(onTranscript: @escaping (String) -> Void) {
        if isActive {
            stop()
            return
        }

        cancel()
        sessionID &+= 1
        let pendingSessionID = sessionID
        isStarting = true
        errorMessage = nil

        startTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.sessionID == pendingSessionID else { return }
            await self.startInternal(
                sessionID: pendingSessionID,
                onTranscript: onTranscript,
                allowRetry: true
            )
        }
    }

    func start(onTranscript: @escaping (String) -> Void) async {
        guard !Task.isCancelled else { return }
        cancel()

        sessionID &+= 1
        let currentSessionID = sessionID
        isStarting = true
        errorMessage = nil

        await startInternal(
            sessionID: currentSessionID,
            onTranscript: onTranscript,
            allowRetry: true
        )
    }

    /// Gracefully stops audio capture and waits briefly for the final punctuated
    /// transcription callback before tearing down the speech task and audio session.
    func stop() {
        guard isRecording else {
            cancel()
            return
        }

        let stoppingSessionID = sessionID
        startTask?.cancel()
        startTask = nil
        isStarting = false
        isRecording = false
        isFinishing = true

        tearDownAudioEngine()

        let request = recognitionRequest
        recognitionRequest = nil
        request?.endAudio()

        if let task = recognitionTask {
            task.finish()
            finishTask?.cancel()
            finishTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(750))
                guard let self, !Task.isCancelled, self.sessionID == stoppingSessionID else { return }
                self.finalizeTeardown()
            }
        } else {
            finalizeTeardown()
        }
    }

    /// Immediately aborts any active, starting, or finishing dictation session.
    func cancel() {
        sessionID &+= 1
        startTask?.cancel()
        startTask = nil
        finishTask?.cancel()
        finishTask = nil
        isStarting = false
        isRecording = false
        isFinishing = false
        usesOnDeviceRecognition = false
        onTranscript = nil

        tearDownAudioEngine()

        let request = recognitionRequest
        recognitionRequest = nil
        request?.endAudio()

        let task = recognitionTask
        recognitionTask = nil
        task?.cancel()

        deactivateAudioSessionIfNeeded()
    }

    func clearError() {
        errorMessage = nil
    }

    // MARK: - Internal Session Lifecycle

    private func startInternal(
        sessionID currentSessionID: UInt64,
        onTranscript: @escaping (String) -> Void,
        allowRetry: Bool
    ) async {
        guard !Task.isCancelled, sessionID == currentSessionID else { return }

        usesOnDeviceRecognition = false

        defer {
            if sessionID == currentSessionID {
                isStarting = false
                startTask = nil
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

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = false
        usesOnDeviceRecognition = false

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

            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            inputNode.removeTap(onBus: 0)

            let hwFormat = inputNode.outputFormat(forBus: 0)
            guard hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 else {
                cancel()
                errorMessage = "Microphone input format is unavailable."
                return
            }

            audioEngine = engine
            recognitionRequest = request
            self.onTranscript = onTranscript

            recognitionTask = Self.startRecognitionTask(
                recognizer: recognizer,
                request: request
            ) { [weak self] text, isFinal, eventError in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionID == currentSessionID else { return }
                    if let text, !text.isEmpty {
                        self.onTranscript?(text)
                    }
                    if isFinal {
                        self.finalizeTeardown()
                    } else if let eventError {
                        self.handleRecognitionError(
                            eventError,
                            sessionID: currentSessionID,
                            allowRetry: allowRetry
                        )
                    }
                }
            }

            Self.installTap(on: inputNode, request: request)
            hasInstalledTap = true

            engine.prepare()
            try engine.start()

            isRecording = true
            isStarting = false
            startTask = nil
        } catch {
            cancel()
            errorMessage = "Could not start voice input: \(error.localizedDescription)"
        }
    }

    private func handleRecognitionError(
        _ eventError: RecognitionEventError,
        sessionID expectedSessionID: UInt64,
        allowRetry: Bool
    ) {
        guard sessionID == expectedSessionID else { return }

        if isFinishing || eventError.isBenign {
            finalizeTeardown()
            return
        }

        if allowRetry, eventError.isOnDeviceFailure, let callback = onTranscript {
            cancel()
            sessionID &+= 1
            let retrySessionID = sessionID
            isStarting = true
            errorMessage = nil
            startTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled, self.sessionID == retrySessionID else { return }
                await self.startInternal(
                    sessionID: retrySessionID,
                    onTranscript: callback,
                    allowRetry: false
                )
            }
            return
        }

        let wasActive = isRecording || isStarting
        cancel()
        if wasActive {
            errorMessage = eventError.localizedDescription
        }
    }

    private func finalizeTeardown() {
        sessionID &+= 1
        finishTask?.cancel()
        finishTask = nil
        startTask?.cancel()
        startTask = nil
        isStarting = false
        isRecording = false
        isFinishing = false
        usesOnDeviceRecognition = false
        onTranscript = nil

        tearDownAudioEngine()

        let request = recognitionRequest
        recognitionRequest = nil
        request?.endAudio()

        let task = recognitionTask
        recognitionTask = nil
        task?.cancel()

        deactivateAudioSessionIfNeeded()
    }

    private func tearDownAudioEngine() {
        if let engine = audioEngine {
            if hasInstalledTap {
                engine.inputNode.removeTap(onBus: 0)
                hasInstalledTap = false
            }
            if engine.isRunning {
                engine.stop()
            }
            audioEngine = nil
        } else {
            hasInstalledTap = false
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
            forName: AVAudioSession.interruptionNotification,
            object: audioSession,
            queue: nil
        ) { [weak self] notification in
            let typeValue = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
                ?? (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
            Task { @MainActor [weak self] in
                guard let self, self.isActive || self.isFinishing else { return }
                if let typeValue,
                   let type = AVAudioSession.InterruptionType(rawValue: typeValue),
                   type == .began {
                    self.stop()
                }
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
                guard let self, self.isActive || self.isFinishing else { return }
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

    nonisolated private static func installTap(
        on node: AVAudioInputNode,
        request: SFSpeechAudioBufferRecognitionRequest
    ) {
        node.removeTap(onBus: 0)
        let requestBox = UncheckedSpeechRequest(request: request)
        node.installTap(onBus: 0, bufferSize: 1024, format: nil) { @Sendable buffer, _ in
            requestBox.request.append(buffer)
        }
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
                    isBenign: Self.isBenignRecognitionError(nsError),
                    isOnDeviceFailure: Self.isOnDeviceRecognitionError(nsError)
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

    nonisolated private static func isOnDeviceRecognitionError(_ error: NSError) -> Bool {
        error.domain == "kAFAssistantErrorDomain"
            && (error.code == 1101 || error.code == 1103 || error.code == 1107 || error.code == 203)
    }
}
