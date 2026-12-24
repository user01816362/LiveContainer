//
//  LCLinuxBackgroundKeepAlive.swift
//  LiveContainerSwiftUI
//
//  Optional background keep-alive so a running Linux OS container (and its
//  forwarded ports) stays alive while LiveContainer is in background.
//
//  Two methods are supported (iOS has no supported background server mode):
//  - Low-precision location: 3 km accuracy, max distance filter, no GPS.
//  - Silent audio: looping zero-volume audio via the `audio` background mode.
//

import AVFoundation
import CoreLocation
import Foundation

@MainActor
final class LCLinuxBackgroundKeepAlive: NSObject, CLLocationManagerDelegate {
    enum Method: String, CaseIterable, Identifiable, Sendable {
        case off
        case location
        case silentAudio = "silent_audio"

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .off: "Off (Suspend in Background)"
            case .location: "Low-Precision Location"
            case .silentAudio: "Silent Audio Loop"
            }
        }
    }

    static let shared = LCLinuxBackgroundKeepAlive()
    static let settingsKey = "lc.linux.keepAliveMethod"

    private let locationManager = CLLocationManager()
    private var silentPlayer: AVAudioPlayer?
    private(set) var method: Method {
        didSet { UserDefaults.standard.set(method.rawValue, forKey: Self.settingsKey) }
    }
    private(set) var isKeepingBackgroundAlive = false
    private var isContainerActive = false
    private var isUpdatingLocation = false

    private override init() {
        let stored = UserDefaults.standard.string(forKey: Self.settingsKey) ?? ""
        self.method = Method(rawValue: stored) ?? .off
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        locationManager.distanceFilter = CLLocationDistanceMax
        locationManager.pausesLocationUpdatesAutomatically = false

        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(handleAudioDeactivation(_:)),
            name: AVAudioSession.didBecomeInactiveNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleAudioResumptionRecommendation(_:)),
            name: AVAudioSession.resumptionRecommendationNotification,
            object: nil
        )
    }

    var isEnabled: Bool { method != .off }

    var statusDescription: String {
        "method=\(method.rawValue) active=\(isKeepingBackgroundAlive) location_authorization=\(authorizationDescription)"
    }

    var authorizationDescription: String {
        switch locationManager.authorizationStatus {
        case .authorizedAlways: "Always"
        case .authorizedWhenInUse: "While Using (background needs Always)"
        case .denied, .restricted: "Denied"
        case .notDetermined: "Not Requested"
        @unknown default: "Unknown"
        }
    }

    func setMethod(_ method: Method, containerActive: Bool) {
        self.method = method
        isContainerActive = containerActive
        reconcile()
    }

    func updateContainerActive(_ active: Bool) {
        guard isContainerActive != active else { return }
        isContainerActive = active
        reconcile()
    }

    private func reconcile() {
        guard isEnabled && isContainerActive else {
            stopLocation()
            stopSilentAudio()
            isKeepingBackgroundAlive = false
            return
        }
        switch method {
        case .off:
            stopLocation()
            stopSilentAudio()
            isKeepingBackgroundAlive = false
        case .location:
            stopSilentAudio()
            startLocation()
        case .silentAudio:
            stopLocation()
            startSilentAudio()
        }
    }

    // MARK: - Low-Precision Location

    private func startLocation() {
        // Always authorization is required to continue after entering background.
        switch locationManager.authorizationStatus {
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            locationManager.requestAlwaysAuthorization()
        default:
            break
        }
        guard locationManager.authorizationStatus == .authorizedAlways
                || locationManager.authorizationStatus == .authorizedWhenInUse else {
            stopLocation()
            isKeepingBackgroundAlive = false
            return
        }
        if !locationManager.allowsBackgroundLocationUpdates {
            locationManager.allowsBackgroundLocationUpdates = true
        }
        if !isUpdatingLocation {
            locationManager.startUpdatingLocation()
            isUpdatingLocation = true
        }
        isKeepingBackgroundAlive = true
    }

    private func stopLocation() {
        if isUpdatingLocation {
            locationManager.stopUpdatingLocation()
            isUpdatingLocation = false
        }
        if locationManager.allowsBackgroundLocationUpdates {
            locationManager.allowsBackgroundLocationUpdates = false
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated { reconcile() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        MainActor.assumeIsolated {
            if let clError = error as? CLError, clError.code == .denied {
                stopLocation()
                isKeepingBackgroundAlive = false
            }
        }
    }

    // MARK: - Silent Audio Loop

    private func startSilentAudio() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            if silentPlayer == nil {
                silentPlayer = try AVAudioPlayer(data: Self.silentWAVData)
                silentPlayer?.numberOfLoops = -1
            }
            silentPlayer?.volume = 0
            silentPlayer?.prepareToPlay()
            silentPlayer?.play()
            isKeepingBackgroundAlive = silentPlayer?.isPlaying == true
        } catch {
            try? session.setActive(false)
            silentPlayer = nil
            isKeepingBackgroundAlive = false
        }
    }

    private func stopSilentAudio() {
        silentPlayer?.stop()
        silentPlayer = nil
        try? AVAudioSession.sharedInstance().setActive(false)
    }

    @objc private nonisolated func handleAudioDeactivation(_ note: Notification) {
        let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
        let deactivatedByApp = context?.source == .app
        MainActor.assumeIsolated {
            guard method == .silentAudio, isContainerActive else { return }
            if !deactivatedByApp {
                isKeepingBackgroundAlive = false
            }
        }
    }

    @objc private nonisolated func handleAudioResumptionRecommendation(_ note: Notification) {
        let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
        let shouldNotResume = context?.recommendation == .shouldNotResume
        MainActor.assumeIsolated {
            guard method == .silentAudio, isContainerActive else { return }
            if !shouldNotResume {
                reconcile()
            }
        }
    }

    /// A tiny valid PCM WAV whose samples are all zero. Playing it at volume 0
    /// keeps the `audio` background mode active without producing sound.
    private static var silentWAVData: Data {
        let sampleRate: UInt32 = 8000
        let samples: UInt32 = 800 // 0.1 s loop
        let dataSize = samples * 2 // 16-bit mono
        var wav = Data()
        wav.append(contentsOf: Array("RIFF".utf8))
        wav.append(contentsOf: withUnsafeBytes(of: (36 + dataSize).littleEndian) { Array($0) })
        wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8))
        wav.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })
        wav.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) }) // PCM
        wav.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) }) // mono
        wav.append(contentsOf: withUnsafeBytes(of: sampleRate.littleEndian) { Array($0) })
        wav.append(contentsOf: withUnsafeBytes(of: (sampleRate * 2).littleEndian) { Array($0) })
        wav.append(contentsOf: withUnsafeBytes(of: UInt16(2).littleEndian) { Array($0) })
        wav.append(contentsOf: withUnsafeBytes(of: UInt16(16).littleEndian) { Array($0) })
        wav.append(contentsOf: Array("data".utf8))
        wav.append(contentsOf: withUnsafeBytes(of: dataSize.littleEndian) { Array($0) })
        wav.append(Data(repeating: 0, count: Int(dataSize)))
        return wav
    }
}
