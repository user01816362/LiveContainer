//
//  LCLocationSimulationView.swift
//  LiveContainerSwiftUI
//
//  Full-screen Apple Maps iOS 27 Liquid Glass Location Simulation experience
//  with live MapKit search, pin simulation, road-snapped multi-waypoint routes,
//  GPX import/export, and user favorites.
//

import CoreLocation
import MapKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LCLocationSimulationView: View {
    enum InteractionMode: String, CaseIterable, Identifiable {
        case pin = "Pin"
        case route = "Route"

        var id: String { rawValue }

        var symbolName: String {
            switch self {
            case .pin: "mappin.and.ellipse"
            case .route: "point.topleft.down.curvedto.point.bottomright.up"
            }
        }
    }

    enum RouteDestination: Hashable {
        case settings
        case ddi
        case pairing
    }

    let signerManager = LCSelfSignerManager.shared
    let locationStore = LCLocationStore.shared
    let routeEngine = LCLocationRouteEngine.shared

    @State var searchEngine = LCLocationSearchEngine()
    @State var cameraPosition: MapCameraPosition = .automatic
    @State var visibleRegion: MKCoordinateRegion?
    @State var activeMapStyle: LCMapDisplayStyle = LCLocationStore.shared.settings.defaultMapStyle
    @State var interactionMode: InteractionMode = .pin

    @State var selectedCoordinate: LCCoordinatePair?
    @State private var selectedTitle: String = ""
    @State var selectedSubtitle: String = ""

    @State var isUpdatingLocation = false
    @State var isStartingRoute = false
    @State var didCopyCoordinates = false
    @State var localError: String?
    @State private var toastMessage: String?

    @State var isManualCoordinateSheetPresented = false
    @State private var isSaveLocationSheetPresented = false
    @State private var editingExistingPlace: LCSavedLocation?
    @State var isImportingGPX = false
    @State var isSaveRouteAlertPresented = false
    @State var saveRouteName = ""
    @State private var showSwitchRouteToPinAlert = false
    @State var pendingDestination: RouteDestination?

    @FocusState var isSearchFocused: Bool
    @Namespace var mapScope

    var body: some View {
        ZStack {
            interactiveMapLayer
            floatingChromeOverlay
        }
        .navigationTitle("Location")
        .toolbarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .navigationDestination(item: $pendingDestination) { destination in
            switch destination {
            case .settings:
                LCLocationSettingsView(
                    onSelectLocation: { place in
                        selectSavedLocation(place, focusCamera: true)
                    },
                    onSelectRecent: { recent in
                        selectRecentLocation(recent)
                    },
                    onSelectRoute: { route in
                        loadRouteOntoMap(route)
                    },
                    onImportGPXRoute: { doc, name in
                        applyImportedGPXDocument(doc, resolvedName: name)
                    }
                )
            case .ddi:
                LCSelfSignerDDIView()
            case .pairing:
                LCSelfSignerPairingVPNView()
            }
        }
        .sheet(isPresented: $isManualCoordinateSheetPresented) {
            LCManualCoordinateSheet(initialCoordinate: selectedCoordinate) { coord, simulateNow in
                interactionMode = .pin
                Task {
                    await selectPin(at: coord.clCoordinate, title: nil, subtitle: nil, focusCamera: true)
                    if simulateNow {
                        requestSimulateSelectedPin()
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $isSaveLocationSheetPresented) {
            LCSavedLocationEditorSheet(
                existingLocation: editingExistingPlace,
                initialCoordinate: selectedCoordinate ?? activeSimulatedCoordinate,
                initialName: editingExistingPlace?.name ?? resolvedPinTitle,
                initialSubtitle: editingExistingPlace?.subtitle ?? selectedSubtitle
            ) { saved in
                locationStore.upsertSavedLocation(saved)
                selectedCoordinate = saved.coordinate
                selectedTitle = saved.name
                selectedSubtitle = saved.subtitle
                toastMessage = editingExistingPlace == nil ? "Saved \(saved.name)." : "Updated \(saved.name)."
                editingExistingPlace = nil
            }
        }
        .fileImporter(
            isPresented: $isImportingGPX,
            allowedContentTypes: [.lcGPX, .xml],
            allowsMultipleSelection: false
        ) { result in
            handleGPXImport(result)
        }
        .alert("Save Route", isPresented: $isSaveRouteAlertPresented) {
            TextField("Route name", text: $saveRouteName)
            Button("Save") {
                if let saved = routeEngine.makeSavedRoute(name: saveRouteName) {
                    locationStore.upsertSavedRoute(saved)
                    toastMessage = "Saved route \"\(saved.name)\"."
                }
                saveRouteName = ""
            }
            Button("Cancel", role: .cancel) {
                saveRouteName = ""
            }
        } message: {
            Text("Save this multi-waypoint route so you can replay or export it anytime.")
        }
        .alert("Stop Active Route?", isPresented: $showSwitchRouteToPinAlert) {
            Button("Stop Route & Simulate Pin", role: .destructive) {
                Task { await simulateSelectedPin() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Stop active route and switch to static pin?")
        }
        .task {
            activeMapStyle = locationStore.settings.defaultMapStyle
            await signerManager.refreshDiagnostics()
            await signerManager.refreshDeviceToolsStatus()
            restoreInitialMapState()
        }
        .onChange(of: locationStore.settings.defaultMapStyle) { _, newStyle in
            activeMapStyle = newStyle
        }
        .lcToast(message: $toastMessage)
    }

    // MARK: - Derived State

    var activeSimulatedCoordinate: LCCoordinatePair? {
        if (routeEngine.isPlaying || routeEngine.isPaused),
           let routeCoord = routeEngine.currentCoordinate,
           routeCoord.isValid {
            return routeCoord
        }
        let tools = signerManager.deviceToolsStatus
        if tools.isSimulatingLocation,
           let lat = tools.simulatedLatitude,
           let lon = tools.simulatedLongitude {
            let pair = LCCoordinatePair(latitude: lat, longitude: lon)
            return pair.isValid ? pair : nil
        }
        return nil
    }

    var isSimulatingActive: Bool {
        routeEngine.isPlaying || routeEngine.isPaused || signerManager.deviceToolsStatus.isSimulatingLocation
    }

    var isSelectedPinMatchingActive: Bool {
        guard let selected = selectedCoordinate, let active = activeSimulatedCoordinate else {
            return false
        }
        return selected.distance(to: active) < 10.0
    }

    var matchedSavedPlaceForPin: LCSavedLocation? {
        guard let coord = selectedCoordinate ?? activeSimulatedCoordinate else { return nil }
        return locationStore.findSavedLocation(near: coord.clCoordinate)
    }

    var resolvedPinTitle: String {
        if !selectedTitle.isEmpty {
            return selectedTitle
        }
        if let matched = matchedSavedPlaceForPin {
            return matched.name
        }
        if let coord = selectedCoordinate {
            return LCCoordinateFormat.format(
                latitude: coord.latitude,
                longitude: coord.longitude,
                style: locationStore.settings.coordinateFormat
            )
        }
        return "Drop a Pin"
    }

    var shouldShowSearchDropdown: Bool {
        isSearchFocused && (!searchEngine.completions.isEmpty || searchEngine.parsedDirectCoordinate != nil)
    }

    var shouldShowRouteOverlay: Bool {
        interactionMode == .route || routeEngine.isPlaying || routeEngine.isPaused
    }

    // MARK: - Floating Liquid Glass Chrome Overlay

    private var floatingChromeOverlay: some View {
        VStack(spacing: 0) {
            topFloatingChrome
                .padding(.horizontal, 14)
                .padding(.top, 6)

            Spacer(minLength: 8)

            HStack(alignment: .bottom, spacing: 12) {
                Spacer(minLength: 0)
                rightMapControlsStack
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            bottomActionCard
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
        }
    }

    // MARK: - Map Interactions & Search

    private func restoreInitialMapState() {
        if let active = activeSimulatedCoordinate {
            selectedCoordinate = active
            if let label = signerManager.deviceToolsStatus.simulatedLabel, !label.isEmpty {
                selectedTitle = label
            } else if let matched = locationStore.findSavedLocation(near: active.clCoordinate) {
                selectedTitle = matched.name
                selectedSubtitle = matched.subtitle
            }
            focusCamera(on: active.clCoordinate, spanDelta: 0.015, animated: false)
            return
        }

        if routeEngine.hasRoute {
            interactionMode = .route
            focusCameraOnRoute(animated: false)
            return
        }

        if let recent = locationStore.recents.first {
            focusCamera(on: recent.clCoordinate, spanDelta: 0.04, animated: false)
        } else if let favorite = locationStore.favorites.first {
            focusCamera(on: favorite.clCoordinate, spanDelta: 0.04, animated: false)
        }
    }

    func handleMapTap(at coordinate: CLLocationCoordinate2D) {
        localError = nil
        switch interactionMode {
        case .pin:
            Task {
                await selectPin(at: coordinate, title: nil, subtitle: nil, focusCamera: false)
            }
        case .route:
            Task {
                let matched = locationStore.findSavedLocation(near: coordinate)
                await routeEngine.addWaypoint(coordinate, name: matched?.name)
            }
        }
    }

    func handleFavoriteMarkerTap(_ favorite: LCSavedLocation) {
        isSearchFocused = false
        switch interactionMode {
        case .pin:
            selectSavedLocation(favorite, focusCamera: true)
        case .route:
            Task {
                await routeEngine.addWaypoint(favorite.clCoordinate, name: favorite.name)
                focusCamera(on: favorite.clCoordinate, spanDelta: 0.015, animated: true)
            }
        }
    }

    private func selectPin(
        at coordinate: CLLocationCoordinate2D,
        title: String?,
        subtitle: String?,
        focusCamera shouldFocus: Bool
    ) async {
        let pair = LCCoordinatePair(coordinate)
        guard pair.isValid else { return }

        selectedCoordinate = pair
        if shouldFocus {
            focusCamera(on: coordinate, spanDelta: 0.012, animated: true)
        }

        if let title, !title.isEmpty {
            selectedTitle = title
            selectedSubtitle = subtitle ?? ""
            return
        }

        if let matched = locationStore.findSavedLocation(near: coordinate) {
            selectedTitle = matched.name
            selectedSubtitle = matched.subtitle
            return
        }

        selectedTitle = LCCoordinateFormat.format(
            latitude: pair.latitude,
            longitude: pair.longitude,
            style: locationStore.settings.coordinateFormat
        )
        selectedSubtitle = "Resolving address…"

        let resolved = await searchEngine.reverseGeocode(coordinate)
        guard selectedCoordinate == pair else { return }
        selectedTitle = resolved.name
        selectedSubtitle = resolved.subtitle
    }

    func selectSavedLocation(_ place: LCSavedLocation, focusCamera shouldFocus: Bool) {
        interactionMode = .pin
        localError = nil
        selectedCoordinate = place.coordinate
        selectedTitle = place.name
        selectedSubtitle = place.subtitle
        if shouldFocus {
            focusCamera(on: place.clCoordinate, spanDelta: 0.012, animated: true)
        }
    }

    private func selectRecentLocation(_ recent: LCRecentLocation) {
        interactionMode = .pin
        localError = nil
        selectedCoordinate = recent.coordinate
        selectedTitle = recent.name
        selectedSubtitle = recent.subtitle
        focusCamera(on: recent.clCoordinate, spanDelta: 0.012, animated: true)
    }

    private func loadRouteOntoMap(_ route: LCSavedRoute) {
        interactionMode = .route
        localError = nil
        routeEngine.loadSavedRoute(route)
        focusCameraOnRoute(animated: true)
        toastMessage = "Loaded route \"\(route.name)\"."
    }

    func applyDirectCoordinateSearch(_ pair: LCCoordinatePair) async {
        isSearchFocused = false
        searchEngine.clearSearch()
        if interactionMode == .route {
            await routeEngine.addWaypoint(pair.clCoordinate)
            focusCamera(on: pair.clCoordinate, spanDelta: 0.012, animated: true)
        } else {
            await selectPin(at: pair.clCoordinate, title: nil, subtitle: nil, focusCamera: true)
        }
    }

    func selectSearchCompletion(_ completion: MKLocalSearchCompletion) async {
        isSearchFocused = false
        guard let result = await searchEngine.resolveCompletion(completion) else {
            localError = "Could not resolve \"\(completion.title)\"."
            return
        }
        searchEngine.clearSearch()

        if interactionMode == .route {
            await routeEngine.addWaypoint(result.coordinate, name: result.name)
            focusCamera(on: result.coordinate, spanDelta: 0.015, animated: true)
        } else {
            await selectPin(
                at: result.coordinate,
                title: result.name,
                subtitle: result.subtitle,
                focusCamera: true
            )
        }
    }

    func submitSearchQuery() async {
        isSearchFocused = false
        let queryText = searchEngine.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !queryText.isEmpty else { return }

        guard let result = await searchEngine.searchQuery(queryText, in: visibleRegion) else {
            localError = "No places found for \"\(queryText)\"."
            return
        }
        searchEngine.clearSearch()

        if interactionMode == .route {
            await routeEngine.addWaypoint(result.coordinate, name: result.name)
            focusCamera(on: result.coordinate, spanDelta: 0.015, animated: true)
        } else {
            await selectPin(
                at: result.coordinate,
                title: result.name,
                subtitle: result.subtitle,
                focusCamera: true
            )
        }
    }

    // MARK: - Simulation & Route Execution

    func requestSimulateSelectedPin() {
        guard selectedCoordinate != nil, !isUpdatingLocation, signerManager.canRunDeviceTunnelOperation else { return }
        if routeEngine.isPlaying || routeEngine.isPaused {
            showSwitchRouteToPinAlert = true
            return
        }
        Task { await simulateSelectedPin() }
    }

    private func simulateSelectedPin() async {
        guard let target = selectedCoordinate, !isUpdatingLocation else { return }
        isUpdatingLocation = true
        localError = nil
        defer { isUpdatingLocation = false }

        routeEngine.stop(clearDeviceLocation: false)

        let label = resolvedPinTitle
        do {
            try await signerManager.setSimulatedLocation(
                latitude: target.latitude,
                longitude: target.longitude,
                label: label
            )
            locationStore.recordRecent(
                name: label,
                subtitle: selectedSubtitle,
                latitude: target.latitude,
                longitude: target.longitude
            )
            if locationStore.settings.naturalGPSDriftEnabled,
               let rpData = LCSelfSignerKeychain.loadRPPairingData(),
               !rpData.isEmpty {
                routeEngine.startStaticDrift(
                    around: target,
                    rpPairingData: rpData,
                    cachedPort: signerManager.pairingStatus.cachedRPPairingPort
                )
            }
            toastMessage = "Simulating \(label)."
        } catch {
            localError = error.localizedDescription
        }
    }

    func startRoutePlayback() async {
        guard !isStartingRoute else { return }
        guard let rpData = LCSelfSignerKeychain.loadRPPairingData(), !rpData.isEmpty else {
            localError = LCSelfSignerError.missingPairingFile.localizedDescription
            return
        }

        isStartingRoute = true
        localError = nil
        defer { isStartingRoute = false }

        do {
            try await routeEngine.startPlayback(
                rpPairingData: rpData,
                cachedPort: signerManager.pairingStatus.cachedRPPairingPort,
                statusProvider: { signerManager.deviceToolsStatus }
            )
            await signerManager.refreshDeviceToolsStatus()
            if let first = routeEngine.waypoints.first {
                locationStore.recordRecent(
                    name: first.name,
                    subtitle: "Route start",
                    latitude: first.latitude,
                    longitude: first.longitude
                )
            }
        } catch {
            localError = error.localizedDescription
        }
    }

    func stopAllSimulation() async {
        guard !isUpdatingLocation else { return }
        isUpdatingLocation = true
        localError = nil
        defer { isUpdatingLocation = false }

        routeEngine.stop(clearDeviceLocation: false)
        do {
            try await signerManager.clearSimulatedLocation()
            toastMessage = "Location simulation stopped."
        } catch {
            localError = error.localizedDescription
        }
    }

    // MARK: - Helpers

    func openSaveOrEditSelectedPin() {
        editingExistingPlace = matchedSavedPlaceForPin
        isSaveLocationSheetPresented = true
    }

    func copyCoordinates(_ text: String) {
        UIPasteboard.general.string = text
        didCopyCoordinates = true
        toastMessage = "Copied coordinates."
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            didCopyCoordinates = false
        }
    }

    func recenterMap() {
        if let active = activeSimulatedCoordinate {
            focusCamera(on: active.clCoordinate, spanDelta: 0.012, animated: true)
        } else if interactionMode == .route && routeEngine.routeCoordinates.count >= 2 {
            focusCameraOnRoute(animated: true)
        } else if let selected = selectedCoordinate {
            focusCamera(on: selected.clCoordinate, spanDelta: 0.012, animated: true)
        } else if let firstWaypoint = routeEngine.waypoints.first {
            focusCamera(on: firstWaypoint.clCoordinate, spanDelta: 0.015, animated: true)
        } else {
            withAnimation(.easeInOut(duration: 0.45)) {
                cameraPosition = .automatic
            }
        }
    }

    func focusCamera(on coordinate: CLLocationCoordinate2D, spanDelta: Double, animated: Bool) {
        let region = MKCoordinateRegion(
            center: coordinate,
            span: MKCoordinateSpan(latitudeDelta: spanDelta, longitudeDelta: spanDelta)
        )
        if animated {
            withAnimation(.easeInOut(duration: 0.45)) {
                cameraPosition = .region(region)
            }
        } else {
            cameraPosition = .region(region)
        }
    }

    private func focusCameraOnRoute(animated: Bool) {
        let coords = routeEngine.routeCoordinates
        guard !coords.isEmpty else { return }

        var minLat = coords[0].latitude
        var maxLat = coords[0].latitude
        var minLon = coords[0].longitude
        var maxLon = coords[0].longitude

        for coord in coords {
            minLat = min(minLat, coord.latitude)
            maxLat = max(maxLat, coord.latitude)
            minLon = min(minLon, coord.longitude)
            maxLon = max(maxLon, coord.longitude)
        }

        let center = CLLocationCoordinate2D(
            latitude: (minLat + maxLat) / 2.0,
            longitude: (minLon + maxLon) / 2.0
        )
        let latDelta = max(0.008, (maxLat - minLat) * 1.45)
        let lonDelta = max(0.008, (maxLon - minLon) * 1.45)
        let region = MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(latitudeDelta: latDelta, longitudeDelta: lonDelta)
        )
        if animated {
            withAnimation(.easeInOut(duration: 0.45)) {
                cameraPosition = .region(region)
            }
        } else {
            cameraPosition = .region(region)
        }
    }

    private func handleGPXImport(_ result: Result<[URL], any Error>) {
        localError = nil
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let didAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didAccess {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            do {
                let data = try Data(contentsOf: url)
                let doc = try LCGPXCodec.parseGPX(data: data)
                let fallback = url.deletingPathExtension().lastPathComponent
                let name = doc.name ?? (fallback.isEmpty ? "GPX Route" : fallback)
                applyImportedGPXDocument(doc, resolvedName: name)
            } catch {
                localError = error.localizedDescription
            }

        case .failure(let error):
            localError = error.localizedDescription
        }
    }

    private func applyImportedGPXDocument(_ doc: LCGPXDocument, resolvedName: String) {
        interactionMode = .route
        routeEngine.loadGPXCoordinates(doc.trackCoordinates, name: resolvedName)
        focusCameraOnRoute(animated: true)
        toastMessage = "Imported \"\(resolvedName)\" (\(doc.trackCoordinates.count) pts)."
    }

    func defaultRouteName() -> String {
        if let first = routeEngine.waypoints.first?.name,
           let last = routeEngine.waypoints.last?.name,
           routeEngine.waypoints.count >= 2,
           first != last {
            return "\(first) to \(last)"
        }
        return "Simulated Route"
    }

    func formatDistance(_ meters: Double) -> String {
        let measurement = Measurement(value: max(0, meters), unit: UnitLength.meters)
        let formatter = MeasurementFormatter()
        formatter.unitOptions = .naturalScale
        formatter.numberFormatter.maximumFractionDigits = 1
        return formatter.string(from: measurement)
    }

    func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else if minutes > 0 {
            return "\(minutes)m \(secs)s"
        }
        return "\(secs)s"
    }
}