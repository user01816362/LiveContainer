//
//  LCLocationSearchEngine.swift
//  LiveContainerSwiftUI
//
//  Modern iOS 26/27 MapKit search autocomplete, direct coordinate parsing,
//  and MKReverseGeocodingRequest reverse geocoding engine.
//

import CoreLocation
import Foundation
import MapKit
import Observation

@MainActor
@Observable
final class LCLocationSearchEngine {
    var query: String = "" {
        didSet {
            guard query != oldValue else { return }
            handleQueryChanged(query)
        }
    }

    private(set) var completions: [MKLocalSearchCompletion] = []
    private(set) var isSearching: Bool = false
    private(set) var parsedDirectCoordinate: LCCoordinatePair?
    private(set) var lastErrorMessage: String?

    @ObservationIgnored private let completer: MKLocalSearchCompleter
    @ObservationIgnored private let delegateProxy: CompleterDelegateProxy
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var activeReverseRequest: MKReverseGeocodingRequest?
    @ObservationIgnored private var reverseGeocodeGeneration: UInt64 = 0

    init() {
        let completer = MKLocalSearchCompleter()
        completer.resultTypes = [.address, .pointOfInterest, .physicalFeature]
        completer.regionPriority = .default

        let proxy = CompleterDelegateProxy()
        self.completer = completer
        self.delegateProxy = proxy
        proxy.onUpdateResults = { [weak self] results in
            self?.completions = results
            self?.isSearching = false
            self?.lastErrorMessage = nil
        }
        proxy.onFail = { [weak self] message in
            self?.isSearching = false
            self?.lastErrorMessage = message
        }
        completer.delegate = proxy
    }

    isolated deinit {
        debounceTask?.cancel()
        activeReverseRequest?.cancel()
        completer.cancel()
        completer.delegate = nil
    }

    // MARK: - Search Controls

    func updateRegion(_ region: MKCoordinateRegion) {
        guard region.center.latitude.isFinite,
              region.center.longitude.isFinite,
              region.span.latitudeDelta > 0,
              region.span.longitudeDelta > 0 else {
            return
        }
        completer.region = region
        completer.regionPriority = .default
    }

    func clearSearch() {
        debounceTask?.cancel()
        debounceTask = nil
        completer.cancel()
        query = ""
        completions = []
        parsedDirectCoordinate = nil
        isSearching = false
        lastErrorMessage = nil
    }

    // MARK: - Completion & Query Resolution

    func resolveCompletion(
        _ completion: MKLocalSearchCompletion
    ) async -> (coordinate: CLLocationCoordinate2D, name: String, subtitle: String)? {
        let request = MKLocalSearch.Request(completion: completion)
        do {
            let response = try await MKLocalSearch(request: request).start()
            guard let item = response.mapItems.first else {
                return nil
            }
            let coordinate = item.location.coordinate
            let name = Self.bestName(for: item, fallback: completion.title)
            let subtitle = Self.bestSubtitle(for: item, excluding: name, fallback: completion.subtitle)
            return (coordinate, name, subtitle)
        } catch {
            return nil
        }
    }

    func searchQuery(
        _ query: String,
        in region: MKCoordinateRegion?
    ) async -> (coordinate: CLLocationCoordinate2D, name: String, subtitle: String)? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let direct = LCCoordinateFormat.parseCoordinates(from: trimmed) {
            let resolved = await reverseGeocode(direct.clCoordinate)
            return (direct.clCoordinate, resolved.name, resolved.subtitle)
        }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = trimmed
        request.resultTypes = [.address, .pointOfInterest, .physicalFeature]
        if let region,
           region.center.latitude.isFinite,
           region.center.longitude.isFinite,
           region.span.latitudeDelta > 0,
           region.span.longitudeDelta > 0 {
            request.region = region
            request.regionPriority = .default
        }

        do {
            let response = try await MKLocalSearch(request: request).start()
            guard let item = response.mapItems.first else {
                return nil
            }
            let coordinate = item.location.coordinate
            let name = Self.bestName(for: item, fallback: trimmed)
            let subtitle = Self.bestSubtitle(for: item, excluding: name, fallback: "")
            return (coordinate, name, subtitle)
        } catch {
            return nil
        }
    }

    // MARK: - Reverse Geocoding (iOS 26+ MKReverseGeocodingRequest)

    func reverseGeocode(_ coordinate: CLLocationCoordinate2D) async -> (name: String, subtitle: String) {
        let fallbackName = LCCoordinateFormat.format(
            latitude: coordinate.latitude,
            longitude: coordinate.longitude,
            style: LCLocationStore.shared.settings.coordinateFormat
        )
        guard LCCoordinatePair(coordinate).isValid else {
            return (fallbackName, "")
        }

        activeReverseRequest?.cancel()
        activeReverseRequest = nil
        reverseGeocodeGeneration &+= 1
        let generation = reverseGeocodeGeneration

        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        guard let request = MKReverseGeocodingRequest(location: location) else {
            return (fallbackName, "")
        }
        activeReverseRequest = request

        do {
            let mapItems = try await request.mapItems
            guard !Task.isCancelled, generation == reverseGeocodeGeneration else {
                return (fallbackName, "")
            }
            activeReverseRequest = nil

            guard let item = mapItems.first else {
                return (fallbackName, "")
            }
            let name = Self.bestName(for: item, fallback: fallbackName)
            let subtitle = Self.bestSubtitle(for: item, excluding: name, fallback: "")
            return (name, subtitle)
        } catch {
            if generation == reverseGeocodeGeneration {
                activeReverseRequest = nil
            }
            return (fallbackName, "")
        }
    }

    // MARK: - Private Helpers

    private func handleQueryChanged(_ newValue: String) {
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        parsedDirectCoordinate = LCCoordinateFormat.parseCoordinates(from: trimmed)

        debounceTask?.cancel()
        debounceTask = nil

        guard !trimmed.isEmpty else {
            completer.cancel()
            completions = []
            isSearching = false
            lastErrorMessage = nil
            return
        }

        isSearching = true
        lastErrorMessage = nil

        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            self.completer.queryFragment = trimmed
        }
    }

    private static func bestName(for item: MKMapItem, fallback: String) -> String {
        let candidates: [String?] = [
            item.name,
            item.address?.shortAddress,
            item.addressRepresentations?.cityWithContext,
            item.addressRepresentations?.cityName,
            fallback
        ]
        for candidate in candidates {
            if let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        return fallback
    }

    private static func bestSubtitle(for item: MKMapItem, excluding name: String, fallback: String) -> String {
        let candidates: [String?] = [
            item.address?.shortAddress,
            item.addressRepresentations?.cityWithContext,
            item.addressRepresentations?.regionName,
            fallback
        ]
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for candidate in candidates {
            guard let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else {
                continue
            }
            if text.lowercased() != normalizedName {
                return text
            }
        }
        return ""
    }
}

// MARK: - Private Completer Delegate Proxy

private final class CompleterDelegateProxy: NSObject, MKLocalSearchCompleterDelegate {
    var onUpdateResults: (@MainActor ([MKLocalSearchCompletion]) -> Void)?
    var onFail: (@MainActor (String?) -> Void)?

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        MainActor.assumeIsolated {
            onUpdateResults?(completer.results)
        }
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: any Error) {
        let nsError = error as NSError
        // Ignore routine cancellations caused by rapid typing.
        let message: String? = (nsError.code == MKError.Code.placemarkNotFound.rawValue)
            ? nil
            : error.localizedDescription
        MainActor.assumeIsolated {
            onFail?(message)
        }
    }
}
