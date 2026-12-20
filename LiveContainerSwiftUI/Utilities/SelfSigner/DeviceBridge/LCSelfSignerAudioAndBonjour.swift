//
//  LCSelfSignerAudioAndBonjour.swift
//  LiveContainerSwiftUI
//
//  Silent AVAudioEngine background keep-alive and Bonjour advertiser/browser
//  helpers for RemotePairing discovery and in-app pairing.
//

import AVFAudio
import Foundation
import Network
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Local Network Authorization Probe (TN3179)

/// Raises and verifies iOS Local Network permission before Bonjour advertising
/// by briefly publishing and browsing `_stikpairprobe._tcp` (declared in Info.plist).
@MainActor
internal final class LCLocalNetworkAuthorizer {
    private static let probeType = "_stikpairprobe._tcp"
    /// `kDNSServiceErr_PolicyDenied` (-65570) per Apple TN3179.
    private static let dnsPolicyDeniedErrorCode = -65570
    private static let denialGrace: TimeInterval = 2.0
    private static let afterAlertGrace: TimeInterval = 4.0

    private var browser: NWBrowser?
    private var listener: NWListener?
    private var continuation: CheckedContinuation<Bool, Never>?
    private var observers: [NSObjectProtocol] = []
    private var policyDenied = false
    private var awayForAlert = false
    private var pendingDenialTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?

    func request(timeout: TimeInterval = 60) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                self.continuation = cont

                let params = NWParameters.tcp
                params.includePeerToPeer = true

                let listener = try? NWListener(using: params)
                listener?.service = NWListener.Service(name: "LiveContainerProbe", type: Self.probeType)
                listener?.newConnectionHandler = { connection in
                    connection.cancel()
                }
                listener?.stateUpdateHandler = { [weak self] state in
                    if case .failed = state {
                        MainActor.assumeIsolated { self?.finish(false) }
                    }
                }
                self.listener = listener

                let browser = NWBrowser(for: .bonjour(type: Self.probeType, domain: nil), using: params)
                browser.stateUpdateHandler = { [weak self] state in
                    MainActor.assumeIsolated { self?.handleBrowserState(state) }
                }
                browser.browseResultsChangedHandler = { [weak self] results, _ in
                    let hasResults = !results.isEmpty
                    if hasResults {
                        MainActor.assumeIsolated { self?.finish(true) }
                    }
                }
                self.browser = browser

                #if canImport(UIKit)
                let center = NotificationCenter.default
                observers = [
                    center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.handleAppResigned() }
                    },
                    center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.handleAppActivated() }
                    },
                ]
                #endif

                listener?.start(queue: .main)
                browser.start(queue: .main)

                timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(timeout))
                    guard !Task.isCancelled else { return }
                    self?.finish(false)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    func cancel() {
        finish(false)
    }

    private func handleBrowserState(_ state: NWBrowser.State) {
        switch state {
        case .failed:
            finish(false)
        case let .waiting(error):
            guard case let .dns(code) = error, Int(code) == Self.dnsPolicyDeniedErrorCode else { return }
            if !policyDenied {
                policyDenied = true
                awayForAlert = false
                scheduleDenial(after: Self.denialGrace)
            }
        case .ready:
            policyDenied = false
            awayForAlert = false
            cancelDenial()
        default:
            break
        }
    }

    private func handleAppResigned() {
        guard policyDenied else { return }
        awayForAlert = true
        cancelDenial()
    }

    private func handleAppActivated() {
        guard policyDenied, awayForAlert else { return }
        awayForAlert = false
        scheduleDenial(after: Self.afterAlertGrace)
    }

    private func scheduleDenial(after delay: TimeInterval) {
        cancelDenial()
        #if canImport(UIKit)
        guard UIApplication.shared.applicationState == .active else {
            awayForAlert = true
            return
        }
        #endif
        pendingDenialTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.policyDenied else { return }
            self.finish(false)
        }
    }

    private func cancelDenial() {
        pendingDenialTask?.cancel()
        pendingDenialTask = nil
    }

    private func finish(_ authorized: Bool) {
        guard let cont = continuation else { return }
        continuation = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        cancelDenial()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        browser?.cancel()
        browser = nil
        listener?.cancel()
        listener = nil
        cont.resume(returning: authorized)
    }
}

// MARK: - Silent AVAudioEngine Background Keep-Alive (iOS 27+)

@MainActor
internal final class LCSelfSignerAudioKeepAlive {
    private static var activeHolders = 0

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private var isActive = false
    private var isInterrupted = false
    private var observers: [NSObjectProtocol] = []
    private var retryTask: Task<Void, Never>?

    func start() {
        guard !isActive else { return }
        guard startPlayback() else {
            if Self.activeHolders == 0 {
                releaseSession()
            }
            return
        }
        isActive = true
        Self.activeHolders += 1
        installObservers()
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        isInterrupted = false
        retryTask?.cancel()
        retryTask = nil
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        stopPlayback()
        if player.engine != nil {
            engine.detach(player)
        }
        Self.activeHolders = max(0, Self.activeHolders - 1)
        if Self.activeHolders == 0 {
            releaseSession()
        }
    }

    private func startPlayback() -> Bool {
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            #endif

            let outputFormat = engine.outputNode.inputFormat(forBus: 0)
            let format: AVAudioFormat
            if outputFormat.sampleRate > 0, outputFormat.channelCount > 0 {
                format = outputFormat
            } else if let fallback = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2) {
                format = fallback
            } else {
                return false
            }
            if player.engine == nil {
                engine.attach(player)
            }
            try engine.connectNode(player, to: engine.mainMixerNode, format: format)

            let frameCount = AVAudioFrameCount(format.sampleRate)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
                return false
            }
            buffer.frameLength = frameCount

            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            try player.playAudio()
            return true
        } catch {
            stopPlayback()
            return false
        }
    }

    private func stopPlayback() {
        if player.engine != nil {
            player.stop()
        }
        engine.stop()
    }

    private var isPlaying: Bool {
        engine.isRunning && player.isPlaying
    }

    private func scheduleResume(force: Bool = false) {
        guard isActive, !isInterrupted, force || !isPlaying else { return }
        retryTask?.cancel()
        retryTask = nil
        if restartPlayback() { return }
        retryTask = Task { [weak self] in
            for delay in [0.5, 1.0, 2.0] {
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled, self.isActive, !self.isInterrupted, !self.isPlaying else {
                    return
                }
                if self.restartPlayback() { return }
            }
        }
    }

    private func restartPlayback() -> Bool {
        stopPlayback()
        return startPlayback()
    }

    private func handleDeactivated() {
        guard isActive, !isInterrupted else { return }
        isInterrupted = true
        retryTask?.cancel()
        retryTask = nil
    }

    private func handleResumptionRecommended() {
        let wasInterrupted = isInterrupted
        isInterrupted = false
        scheduleResume(force: wasInterrupted)
    }

    private func handleMediaServicesReset() {
        guard isActive else { return }
        engine = AVAudioEngine()
        player = AVAudioPlayerNode()
        isInterrupted = false
        scheduleResume(force: true)
    }

    private func installObservers() {
        let center = NotificationCenter.default
        func addSimpleObserver(
            _ name: Notification.Name,
            object: Any? = nil,
            _ handler: @escaping @MainActor (LCSelfSignerAudioKeepAlive) -> Void
        ) {
            let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    handler(self)
                }
            }
            observers.append(token)
        }

        #if os(iOS)
        let deactivatedToken = center.addObserver(
            forName: AVAudioSession.didBecomeInactiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            let isExternal = context?.source != .app
            MainActor.assumeIsolated {
                guard let self, isExternal else { return }
                self.handleDeactivated()
            }
        }
        observers.append(deactivatedToken)

        addSimpleObserver(AVAudioSession.resumptionRecommendationNotification) { me in
            me.handleResumptionRecommended()
        }
        addSimpleObserver(AVAudioSession.routeChangeNotification) { me in
            me.scheduleResume()
        }
        addSimpleObserver(AVAudioSession.mediaServicesWereResetNotification) { me in
            me.handleMediaServicesReset()
        }
        #endif

        addSimpleObserver(.AVAudioEngineConfigurationChange, object: engine) { me in
            me.scheduleResume()
        }
        #if canImport(UIKit)
        addSimpleObserver(UIApplication.didBecomeActiveNotification) { me in
            me.isInterrupted = false
            me.scheduleResume()
        }
        #endif
    }

    private func releaseSession() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: [.notifyOthersOnDeactivation])
        try? session.setCategory(.ambient)
        #endif
    }
}

// MARK: - Bonjour Advertiser & Browser Helpers

@MainActor
internal final class LCPairableHostAdvertiser: NSObject, NetServiceDelegate {
    private var service: NetService?
    private var publishContinuation: CheckedContinuation<Void, Error>?
    private var publishTimeoutTask: Task<Void, Never>?

    func publishAndConfirm(
        serviceID: String,
        port: Int32,
        txtRecords: [String: Data],
        timeout: TimeInterval = 10.0
    ) async throws {
        stop()

        let txtData = NetService.data(fromTXTRecord: txtRecords)
        guard !txtRecords.isEmpty, !txtData.isEmpty else {
            throw LCSelfSignerError.pairingFailed("Bonjour pairing TXT record payload was empty.")
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.publishContinuation = cont
                let netService = NetService(
                    domain: "",
                    type: "_remotepairing-pairable-host._tcp.",
                    name: serviceID,
                    port: port
                )
                netService.delegate = self
                netService.setTXTRecord(txtData)
                self.service = netService
                netService.publish()

                publishTimeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(timeout))
                    guard !Task.isCancelled, let self, self.publishContinuation != nil else { return }
                    self.resolvePublish(
                        .failure(
                            LCSelfSignerError.pairingFailed(
                                "Timed out registering Bonjour pairing service. Check that Wi-Fi and Local Network permission are enabled."
                            )
                        )
                    )
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.stop()
            }
        }
    }

    func stop() {
        publishTimeoutTask?.cancel()
        publishTimeoutTask = nil
        if let cont = publishContinuation {
            publishContinuation = nil
            cont.resume(throwing: CancellationError())
        }
        service?.delegate = nil
        service?.stop()
        service = nil
    }

    private func resolvePublish(_ result: Result<Void, Error>) {
        publishTimeoutTask?.cancel()
        publishTimeoutTask = nil
        guard let cont = publishContinuation else { return }
        publishContinuation = nil
        cont.resume(with: result)
    }

    nonisolated func netServiceDidPublish(_ sender: NetService) {
        MainActor.assumeIsolated {
            resolvePublish(.success(()))
        }
    }

    nonisolated func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        let code = errorDict[NetService.errorCode]?.intValue ?? 0
        MainActor.assumeIsolated {
            let message: String
            if code == -72008 || code == -65570 {
                message = "Local Network permission is off. Enable it in Settings › LiveContainer › Local Network, then try again."
            } else {
                message = "Failed to advertise LiveContainer over Bonjour (code \(code)). Make sure Wi-Fi and Local Network permission are enabled."
            }
            resolvePublish(.failure(LCSelfSignerError.pairingFailed(message)))
        }
    }
}

@MainActor
internal final class LCRPPairingBonjourBrowser: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var resolvingServices: [NetService] = []
    private var discoveredPorts: [UInt16] = []
    private var seenPorts = Set<UInt16>()
    private var continuation: CheckedContinuation<[UInt16], Never>?
    private var timeoutTask: Task<Void, Never>?

    func discoverPorts(timeout: TimeInterval = 2.0) async -> [UInt16] {
        await withCheckedContinuation { cont in
            self.continuation = cont
            self.browser.delegate = self
            self.browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
            self.timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                self?.finish()
            }
        }
    }

    private func finish() {
        timeoutTask?.cancel()
        timeoutTask = nil
        browser.stop()
        browser.delegate = nil
        for service in resolvingServices {
            service.stop()
            service.delegate = nil
        }
        resolvingServices.removeAll()
        if let cont = continuation {
            continuation = nil
            cont.resume(returning: discoveredPorts)
        }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        nonisolated(unsafe) let foundService = service
        MainActor.assumeIsolated {
            foundService.delegate = self
            resolvingServices.append(foundService)
            foundService.resolve(withTimeout: 1.5)
        }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        MainActor.assumeIsolated {
            finish()
        }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let resolvedPort = sender.port
        MainActor.assumeIsolated {
            if resolvedPort > 0 && resolvedPort <= Int(UInt16.max) {
                let port = UInt16(resolvedPort)
                if port != 62078 && seenPorts.insert(port).inserted {
                    discoveredPorts.append(port)
                }
            }
        }
    }
}
