//
//  LCLinuxBackgroundKeepAlive.swift
//  LiveContainerSwiftUI
//
//  Optional low-precision location keep-alive so a running Linux OS container
//  (and its forwarded ports) stays alive while LiveContainer is in background.
//  Uses reduced/3 km accuracy with distanceFilter = max, so GPS is not activated.
//

import CoreLocation
import Foundation

@MainActor
final class LCLinuxBackgroundKeepAlive: NSObject, CLLocationManagerDelegate {
    static let shared = LCLinuxBackgroundKeepAlive()
    static let settingsKey = "lc.linux.keepAliveInBackground"

    private let locationManager = CLLocationManager()
    private(set) var isEnabled: Bool {
        didSet { UserDefaults.standard.set(isEnabled, forKey: Self.settingsKey) }
    }
    private(set) var isKeepingBackgroundAlive = false
    private var isContainerActive = false
    private var isUpdating = false

    var authorizationDescription: String {
        switch locationManager.authorizationStatus {
        case .authorizedAlways: "Always"
        #if !os(macOS)
        case .authorizedWhenInUse: "While Using (background needs Always)"
        #endif
        case .denied, .restricted: "Denied"
        case .notDetermined: "Not Requested"
        @unknown default: "Unknown"
        }
    }

    private override init() {
        self.isEnabled = UserDefaults.standard.bool(forKey: Self.settingsKey)
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        locationManager.distanceFilter = CLLocationDistanceMax
        locationManager.pausesLocationUpdatesAutomatically = false
    }

    func setEnabled(_ enabled: Bool, containerActive: Bool) {
        isEnabled = enabled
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
            stopUpdates()
            return
        }
        // Always authorization is required to keep updating after the app
        // enters background; request it while LiveContainer is in foreground.
        switch locationManager.authorizationStatus {
        case .notDetermined:
            #if !os(macOS)
            locationManager.requestWhenInUseAuthorization()
            #endif
        #if !os(macOS)
        case .authorizedWhenInUse:
            locationManager.requestAlwaysAuthorization()
        #endif
        default:
            break
        }
        guard hasBackgroundAuthorization else {
            stopUpdates()
            return
        }
        if !locationManager.allowsBackgroundLocationUpdates {
            locationManager.allowsBackgroundLocationUpdates = true
        }
        if !isUpdating {
            locationManager.startUpdatingLocation()
            isUpdating = true
        }
        isKeepingBackgroundAlive = true
    }

    private var hasBackgroundAuthorization: Bool {
        #if os(macOS)
        locationManager.authorizationStatus == .authorizedAlways
        #else
        locationManager.authorizationStatus == .authorizedAlways
            || locationManager.authorizationStatus == .authorizedWhenInUse
        #endif
    }

    private func stopUpdates() {
        if isUpdating {
            locationManager.stopUpdatingLocation()
            isUpdating = false
        }
        if locationManager.allowsBackgroundLocationUpdates {
            locationManager.allowsBackgroundLocationUpdates = false
        }
        isKeepingBackgroundAlive = false
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated { reconcile() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        MainActor.assumeIsolated {
            if let clError = error as? CLError, clError.code == .denied {
                stopUpdates()
            }
        }
    }
}
