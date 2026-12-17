//
//  LCAgentVoiceInputController.swift
//  LiveContainerSwiftUI
//
//  MainActor Observable controller for native on-device voice dictation using
//  Apple Speech and AVFoundation with zero external API keys.
//

import AVFoundation
import Foundation
import Observation
import Speech

@MainActor
@Observable
final class LCAgentVoiceInputController {
    private(set) var isRecording = false
    private(set) var errorMessage: String?
    private(set) var usesOnDeviceRecognition = false

    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var onTranscript: ((String) -> Void)?
    @ObservationIgnored private var hasInstalledTap = false
    @ObservationIgnored private var didActivateAudioSession = false
    @ObservationIgnored private var isStarting = false
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var sessionID: UInt64 = 0

    func toggle(onTranscript: @escaping (String) -> Void) {
        if isRecording || isStarting {
            stop()
            return
        }

        sessionID &+= 1
        let pendingSessionID = sessionID
        isStarting = true
        errorMessage = nil
        startTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.sessionID == pendingSessionID else { return }
            await self.start(onTranscript: onTranscript)
        }
    }

    func start(onTranscript: @escaping (String) -> Void) async {
        guard !Task.isCancelled else { return }
        if isRecording {
            stop()
        }

        sessionID &+= 1
        let currentSessionID = sessionID
        isStarting = true
        errorMessage = nil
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

        let recognizer = SFSpeechRecognizer(locale: .current)
            ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        guard let recognizer, recognizer.isAvailable else {
            errorMessage = "Speech recognition is currently unavailable."
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
            usesOnDeviceRecognition = true
        }

        do {
            #if os(iOS)
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.record, mode: .measurement, options: [.duckOthers])
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
            didActivateAudioSession = true
            #endif

            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let recordingFormat = inputNode.outputFormat(forBus: 0)
            guard recordingFormat.sampleRate > 0, recordingFormat.channelCount > 0 else {
                stop()
                errorMessage = "Microphone input format is unavailable."
                return
            }

            audioEngine = engine
            recognitionRequest = request
            self.onTranscript = onTranscript

            Self.installTap(on: inputNode, format: recordingFormat, request: request)
            hasInstalledTap = true

            engine.prepare()
            try engine.start()

            isRecording = true
            isStarting = false
            startTask = nil

            recognitionTask = Self.startRecognitionTask(
                recognizer: recognizer,
                request: request
            ) { [weak self] text, isFinal, errorDescription in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionID == currentSessionID else { return }
                    if let text {
                        self.onTranscript?(text)
                    }
                    if isFinal {
                        self.stop()
                    } else if let errorDescription {
                        let wasRecording = self.isRecording
                        self.stop()
                        if wasRecording {
                            self.errorMessage = errorDescription
                        }
                    }
                }
            }
        } catch {
            stop()
            errorMessage = "Could not start voice input: \(error.localizedDescription)"
        }
    }

    func stop() {
        sessionID &+= 1
        startTask?.cancel()
        startTask = nil
        isStarting = false
        isRecording = false
        usesOnDeviceRecognition = false
        onTranscript = nil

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

        let request = recognitionRequest
        recognitionRequest = nil
        request?.endAudio()

        let task = recognitionTask
        recognitionTask = nil
        task?.cancel()

        #if os(iOS)
        if didActivateAudioSession {
            didActivateAudioSession = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    func clearError() {
        errorMessage = nil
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
        format: AVAudioFormat,
        request: SFSpeechAudioBufferRecognitionRequest
    ) {
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
    }

    nonisolated private static func startRecognitionTask(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onEvent: @escaping @Sendable (String?, Bool, String?) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let errorDescription = error?.localizedDescription
            onEvent(text, isFinal, errorDescription)
        }
    }
}
