//
//  LCSelfSignerAudioAndBonjour.swift
//  LiveContainerSwiftUI
//
//  Silent AVAudioEngine background keep-alive and Bonjour advertiser/browser
//  helpers for RemotePairing discovery and in-app pairing.
//

import AVFAudio
import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Silent AVAudioEngine Background Keep-Alive (iOS 27+)

@MainActor
internal final class LCSelfSignerAudioKeepAlive {
    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private var isActive = false
    private var isInterrupted = false
    private var observers: [NSObjectProtocol] = []
    private var retryTask: Task<Void, Never>?

    func start() {
        guard !isActive else { return }
        guard startPlayback() else {
            releaseSession()
            return
        }
        isActive = true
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
        releaseSession()
    }

    private func startPlayback() -> Bool {
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            #endif

            let format = engine.outputNode.inputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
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
internal final class LCPairableHostAdvertiser {
    private var service: NetService?

    func publish(serviceID: String, port: Int32, txtRecords: [String: Data]) {
        stop()
        let netService = NetService(
            domain: "",
            type: "_remotepairing-pairable-host._tcp.",
            name: serviceID,
            port: port
        )
        netService.setTXTRecord(NetService.data(fromTXTRecord: txtRecords))
        netService.publish()
        self.service = netService
    }

    func stop() {
        service?.stop()
        service = nil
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
