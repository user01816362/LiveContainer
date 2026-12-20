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
    private enum InteractionMode: String, CaseIterable, Identifiable {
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

    private enum RouteDestination: Hashable {
        case settings
        case ddi
        case pairing
    }

    private let signerManager = LCSelfSignerManager.shared
    private let locationStore = LCLocationStore.shared
    private let routeEngine = LCLocationRouteEngine.shared

    @State private var searchEngine = LCLocationSearchEngine()
    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var visibleRegion: MKCoordinateRegion?
    @State private var activeMapStyle: LCMapDisplayStyle = LCLocationStore.shared.settings.defaultMapStyle
    @State private var interactionMode: InteractionMode = .pin

    @State private var selectedCoordinate: LCCoordinatePair?
    @State private var selectedTitle: String = ""
    @State private var selectedSubtitle: String = ""

    @State private var isUpdatingLocation = false
    @State private var isStartingRoute = false
    @State private var didCopyCoordinates = false
    @State private var localError: String?
    @State private var toastMessage: String?

    @State private var isManualCoordinateSheetPresented = false
    @State private var isSaveLocationSheetPresented = false
    @State private var editingExistingPlace: LCSavedLocation?
    @State private var isImportingGPX = false
    @State private var isSaveRouteAlertPresented = false
    @State private var saveRouteName = ""
    @State private var showSwitchRouteToPinAlert = false
    @State private var pendingDestination: RouteDestination?

    @FocusState private var isSearchFocused: Bool
    @Namespace private var mapScope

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

    private var activeSimulatedCoordinate: LCCoordinatePair? {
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

    private var isSimulatingActive: Bool {
        routeEngine.isPlaying || routeEngine.isPaused || signerManager.deviceToolsStatus.isSimulatingLocation
    }

    private var isSelectedPinMatchingActive: Bool {
        guard let selected = selectedCoordinate, let active = activeSimulatedCoordinate else {
            return false
        }
        return selected.distance(to: active) < 10.0
    }

    private var matchedSavedPlaceForPin: LCSavedLocation? {
        guard let coord = selectedCoordinate ?? activeSimulatedCoordinate else { return nil }
        return locationStore.findSavedLocation(near: coord.clCoordinate)
    }

    private var resolvedPinTitle: String {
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

    private var shouldShowSearchDropdown: Bool {
        isSearchFocused && (!searchEngine.completions.isEmpty || searchEngine.parsedDirectCoordinate != nil)
    }

    private var shouldShowRouteOverlay: Bool {
        interactionMode == .route || routeEngine.isPlaying || routeEngine.isPaused
    }

    // MARK: - Full-Screen Map Layer

    private var interactiveMapLayer: some View {
        MapReader { proxy in
            Map(position: $cameraPosition, scope: mapScope) {
                // Saved Favorites subtle markers
                ForEach(locationStore.favorites) { favorite in
                    Annotation(favorite.name, coordinate: favorite.clCoordinate, anchor: .center) {
                        Button {
                            handleFavoriteMarkerTap(favorite)
                        } label: {
                            Image(systemName: favorite.symbolName)
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .background(favorite.tagColor.color, in: Circle())
                                .overlay {
                                    Circle()
                                        .strokeBorder(.white, lineWidth: 2)
                                }
                                .shadow(color: .black.opacity(0.25), radius: 3, y: 1.5)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(favorite.name)
                    }
                }

                // Route Polyline & Numbered Waypoints
                if shouldShowRouteOverlay {
                    if routeEngine.routeCoordinates.count >= 2 {
                        MapPolyline(coordinates: routeEngine.routeCoordinates.map(\.clCoordinate))
                            .stroke(
                                routeEngine.isPlaying ? Color.green : Color.blue,
                                style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round)
                            )
                    }

                    ForEach(routeEngine.waypoints.enumerated(), id: \.element.id) { index, waypoint in
                        let isFirst = index == 0
                        let isLast = index == routeEngine.waypoints.count - 1 && routeEngine.waypoints.count > 1
                        let badgeColor: Color = isFirst ? .green : (isLast ? .red : .blue)
                        Annotation(waypoint.name, coordinate: waypoint.clCoordinate, anchor: .center) {
                            Text("\(index + 1)")
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .frame(width: 24, height: 24)
                                .background(badgeColor, in: Circle())
                                .overlay {
                                    Circle()
                                        .strokeBorder(.white, lineWidth: 2)
                                }
                                .shadow(color: .black.opacity(0.28), radius: 3, y: 1.5)
                        }
                    }
                }

                // Active Simulated Location Marker (Pulsing Emerald + Bearing Arrow)
                if let active = activeSimulatedCoordinate {
                    Annotation("", coordinate: active.clCoordinate, anchor: .center) {
                        ActiveSimulatedLocationMarker(
                            isMoving: routeEngine.isPlaying,
                            bearingDegrees: routeEngine.currentBearing
                        )
                    }
                }

                // Selected Target Pin (when different from active or idle)
                if interactionMode == .pin,
                   let selected = selectedCoordinate,
                   !isSelectedPinMatchingActive {
                    Annotation("", coordinate: selected.clCoordinate, anchor: .bottom) {
                        SelectedTargetPinMarker(
                            tint: matchedSavedPlaceForPin?.tagColor.color ?? .blue,
                            symbolName: matchedSavedPlaceForPin?.symbolName ?? "mappin"
                        )
                    }
                }
            }
            .mapStyle(activeMapStyle.mapStyle(realisticElevation: locationStore.settings.realisticElevation3D))
            .mapControls {
                MapCompass(scope: mapScope)
                MapScaleView(alignment: .leading, scope: mapScope)
            }
            .mapScope(mapScope)
            .onMapCameraChange(frequency: .onEnd) { context in
                visibleRegion = context.region
                searchEngine.updateRegion(context.region)
            }
            .onTapGesture(count: 1, coordinateSpace: LocalCoordinateSpace.local) { point in
                isSearchFocused = false
                guard let coord = proxy.convert(point, from: LocalCoordinateSpace.local) else { return }
                handleMapTap(at: coord)
            }
            .ignoresSafeArea()
        }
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

    // MARK: - Top Floating Chrome (Search + Autocomplete + Mode/Status Row)

    private var topFloatingChrome: some View {
        VStack(spacing: 8) {
            GlassEffectContainer(spacing: 8) {
                VStack(spacing: 8) {
                    // Floating Search Capsule
                    HStack(spacing: 8) {
                        if searchEngine.isSearching {
                            ProgressView()
                                .controlSize(.small)
                                .frame(width: 20, height: 20)
                        } else {
                            Image(systemName: "magnifyingglass")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 20, height: 20)
                        }

                        TextField("Search places or coordinates…", text: $searchEngine.query)
                            .font(.subheadline)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                            .focused($isSearchFocused)
                            .onSubmit {
                                Task { await submitSearchQuery() }
                            }

                        if !searchEngine.query.isEmpty {
                            Button {
                                searchEngine.clearSearch()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear search")
                        }

                        Button {
                            isSearchFocused = false
                            isManualCoordinateSheetPresented = true
                        } label: {
                            Image(systemName: "number.circle")
                                .font(.title3)
                                .foregroundStyle(.blue)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Enter Manual Coordinates")
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .glassEffect(.regular.interactive(), in: .capsule)

                    // Second Compact Row: Mode Switcher + Live Status Pill
                    HStack(spacing: 8) {
                        modeSwitcherPill
                        Spacer(minLength: 4)
                        statusPillView
                    }
                }
            }

            // Live Autocomplete Dropdown
            if shouldShowSearchDropdown {
                searchDropdownCard
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: shouldShowSearchDropdown)
    }

    private var modeSwitcherPill: some View {
        GlassEffectContainer(spacing: 4) {
            HStack(spacing: 2) {
                ForEach(InteractionMode.allCases) { mode in
                    let isSelected = interactionMode == mode
                    Button {
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                            interactionMode = mode
                        }
                    } label: {
                        Label(mode.rawValue, systemImage: mode.symbolName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isSelected ? .white : .primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background {
                                if isSelected {
                                    Capsule()
                                        .fill(.blue)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(3)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
    }

    @ViewBuilder
    private var statusPillView: some View {
        if routeEngine.isPlaying {
            let speedKmh = routeEngine.speedMps * 3.6
            let verb: String = switch routeEngine.transportMode {
            case .walking: "Walking"
            case .cycling: "Cycling"
            case .driving: "Driving"
            }
            HStack(spacing: 6) {
                PulsingStatusDot(color: .green)
                Text(String(format: "%@ · %.1f km/h", verb, speedKmh))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .glassEffect(.regular, in: .capsule)
        } else if routeEngine.isPaused {
            HStack(spacing: 6) {
                Circle()
                    .fill(.orange)
                    .frame(width: 7, height: 7)
                Text("Route Paused")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .glassEffect(.regular, in: .capsule)
        } else if signerManager.deviceToolsStatus.isSimulatingLocation {
            HStack(spacing: 6) {
                PulsingStatusDot(color: .green)
                Text("Simulating")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .glassEffect(.regular, in: .capsule)
        } else if !signerManager.deviceToolsStatus.ddiMounted {
            Button {
                pendingDestination = .ddi
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(.orange)
                        .frame(width: 7, height: 7)
                    Text("DDI Auto-Mounts")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens Developer Disk Image settings")
        }
    }

    private var searchDropdownCard: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let direct = searchEngine.parsedDirectCoordinate {
                    Button {
                        Task { await applyDirectCoordinateSearch(direct) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "mappin.and.ellipse")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.blue)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Jump to Coordinates")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text(
                                    LCCoordinateFormat.format(
                                        latitude: direct.latitude,
                                        longitude: direct.longitude,
                                        style: locationStore.settings.coordinateFormat
                                    )
                                )
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if !searchEngine.completions.isEmpty {
                        Divider().padding(.leading, 48)
                    }
                }

                let topCompletions = Array(searchEngine.completions.prefix(6))
                ForEach(topCompletions, id: \.self) { completion in
                    Button {
                        Task { await selectSearchCompletion(completion) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "magnifyingglass")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(completion.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if !completion.subtitle.isEmpty {
                                    Text(completion.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if completion != topCompletions.last {
                        Divider().padding(.leading, 48)
                    }
                }
            }
        }
        .frame(maxHeight: 240)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - Right Floating Liquid Glass Map Controls Stack

    private var rightMapControlsStack: some View {
        let matchedPlace = matchedSavedPlaceForPin
        let isSavedOrFav = matchedPlace?.isFavorite == true

        return GlassEffectContainer(spacing: 10) {
            VStack(spacing: 10) {
                // Map Style Menu
                Menu {
                    Picker("Map Style", selection: $activeMapStyle) {
                        ForEach(LCMapDisplayStyle.allCases) { style in
                            Label(style.displayName, systemImage: style.symbolName).tag(style)
                        }
                    }

                    Divider()

                    Button {
                        locationStore.updateSettings { $0.realisticElevation3D.toggle() }
                    } label: {
                        Label(
                            "3D Realistic Elevation",
                            systemImage: locationStore.settings.realisticElevation3D ? "checkmark" : "mountain.2"
                        )
                    }
                } label: {
                    Image(systemName: "map.fill")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Map Style")

                // Recenter Camera
                Button {
                    recenterMap()
                } label: {
                    Image(systemName: "location.fill")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Recenter Map")

                // Save / Favorite Selected Pin
                Button {
                    openSaveOrEditSelectedPin()
                } label: {
                    Image(systemName: isSavedOrFav ? "star.fill" : "star")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(isSavedOrFav ? .yellow : .primary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .disabled((selectedCoordinate ?? activeSimulatedCoordinate) == nil)
                .accessibilityLabel(isSavedOrFav ? "Edit Favorite Place" : "Save Place")

                // Location Settings & Saved Places
                Button {
                    isSearchFocused = false
                    pendingDestination = .settings
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Location Settings & Saved Places")
            }
        }
    }

    // MARK: - Bottom Floating Liquid Glass Action Card

    private var bottomActionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if interactionMode == .pin {
                pinModeCardContent
            } else {
                routeModeCardContent
            }
        }
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    // MARK: Pin Mode Card

    private var pinModeCardContent: some View {
        let displayedCoord = selectedCoordinate ?? activeSimulatedCoordinate
        let matchedPlace = matchedSavedPlaceForPin

        return VStack(alignment: .leading, spacing: 12) {
            // Selected Pin Header
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(displayedCoord == nil ? "Tap Map to Choose Location" : resolvedPinTitle)
                        .font(.headline)
                        .lineLimit(1)

                    if !selectedSubtitle.isEmpty {
                        Text(selectedSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if displayedCoord == nil {
                        Text("Search above, tap the map, or enter coordinates.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if let coord = displayedCoord {
                        let formatted = LCCoordinateFormat.format(
                            latitude: coord.latitude,
                            longitude: coord.longitude,
                            style: locationStore.settings.coordinateFormat
                        )
                        HStack(spacing: 6) {
                            Text(formatted)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            Button {
                                copyCoordinates(formatted)
                            } label: {
                                Image(systemName: didCopyCoordinates ? "checkmark" : "doc.on.doc")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(didCopyCoordinates ? .green : .blue)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Copy Coordinates")
                        }
                    }
                }

                Spacer(minLength: 4)

                if displayedCoord != nil {
                    Button {
                        openSaveOrEditSelectedPin()
                    } label: {
                        Image(systemName: matchedPlace?.isFavorite == true ? "star.fill" : "star")
                            .font(.title3)
                            .foregroundStyle(matchedPlace?.isFavorite == true ? .yellow : .secondary)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(matchedPlace == nil ? "Save Place" : "Edit Saved Place")
                }
            }

            // User Favorites Quick Strip (ONLY user's saved favorites; hidden when empty)
            if !locationStore.favorites.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(locationStore.favorites) { fav in
                            Button {
                                selectSavedLocation(fav, focusCamera: true)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: fav.symbolName)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(fav.tagColor.color)
                                    Text(fav.name)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }

            // Inline Busy Progress or Error/Pairing Notice
            inlineFeedbackSection

            // Primary CTAs (Liquid Glass Only)
            pinPrimaryActionButtons
        }
    }

    @ViewBuilder
    private var pinPrimaryActionButtons: some View {
        let isBusy = isUpdatingLocation || signerManager.isBusy
        let canSimulate = signerManager.canRunDeviceTunnelOperation && !isBusy
        let hasTarget = selectedCoordinate != nil

        GlassEffectContainer(spacing: 10) {
            if !isSimulatingActive {
                Button {
                    requestSimulateSelectedPin()
                } label: {
                    Label(
                        isUpdatingLocation ? "Simulating…" : "Simulate Location",
                        systemImage: "location.north.circle.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .tint(.blue)
                .controlSize(.large)
                .disabled(!hasTarget || !canSimulate)
            } else if isSelectedPinMatchingActive || !hasTarget {
                Button {
                    Task { await stopAllSimulation() }
                } label: {
                    Label(
                        isUpdatingLocation ? "Stopping…" : "Stop Simulation",
                        systemImage: "location.slash.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .tint(.red)
                .controlSize(.large)
                .disabled(isBusy)
            } else {
                HStack(spacing: 10) {
                    Button {
                        requestSimulateSelectedPin()
                    } label: {
                        Label("Move Here", systemImage: "location.north.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.blue)
                    .controlSize(.large)
                    .disabled(!canSimulate)

                    Button {
                        Task { await stopAllSimulation() }
                    } label: {
                        Label("Stop", systemImage: "location.slash.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .tint(.red)
                    .controlSize(.large)
                    .disabled(isBusy)
                }
            }
        }
    }

    // MARK: Route Mode Card

    private var routeModeCardContent: some View {
        let speedRange = routeEngine.transportMode.speedRangeMps
        let speedKmh = routeEngine.speedMps * 3.6
        let minKmh = speedRange.lowerBound * 3.6
        let maxKmh = speedRange.upperBound * 3.6

        return VStack(alignment: .leading, spacing: 11) {
            // Route Summary Header + Actions Menu
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    if routeEngine.waypoints.isEmpty {
                        Text("Tap Map to Add Stops")
                            .font(.headline)
                        Text("Drop 2 or more waypoints or import a GPX track.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        let stopCount = routeEngine.waypoints.count
                        let distText = formatDistance(routeEngine.totalDistanceMeters)
                        let etaText = formatDuration(routeEngine.estimatedTotalSeconds)
                        Text(
                            routeEngine.hasRoute
                                ? "\(stopCount) Stops · \(distText) · \(etaText)"
                                : "\(stopCount) Stop · Tap another point"
                        )
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)

                        if routeEngine.isCalculatingRoute {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("Snapping route to roads…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else if let status = routeEngine.statusMessage, !status.isEmpty {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 4)

                routeActionsMenu
            }

            // Live Playback Progress Bar
            if routeEngine.isPlaying || routeEngine.isPaused {
                VStack(spacing: 4) {
                    ProgressView(value: min(max(routeEngine.progressFraction, 0), 1))
                        .tint(.green)
                    HStack {
                        Text("\(formatDistance(routeEngine.traveledMeters)) / \(formatDistance(routeEngine.totalDistanceMeters))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("ETA \(formatDuration(routeEngine.estimatedRemainingSeconds))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // Transport Mode Pills
            HStack(spacing: 6) {
                ForEach(LCRouteTransportMode.allCases) { mode in
                    let isSelected = routeEngine.transportMode == mode
                    Button {
                        Task { await routeEngine.setTransportMode(mode, resetSpeedToDefault: true) }
                    } label: {
                        Label(mode.displayName, systemImage: mode.symbolName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isSelected ? .white : .primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(
                                isSelected ? Color.blue : Color.primary.opacity(0.08),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(routeEngine.isPlaying)
                }
            }

            // Speed Slider
            VStack(spacing: 4) {
                HStack {
                    Text("Speed")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "%.1f km/h", speedKmh))
                        .font(.caption.weight(.semibold).monospacedDigit())
                }

                @Bindable var engine = routeEngine
                Slider(
                    value: $engine.speedKmhProjection,
                    in: minKmh...maxKmh,
                    step: 0.5
                )
                .tint(.blue)
                .accessibilityLabel("Route Speed")
            }

            // Loop Mode Pills
            HStack(spacing: 6) {
                ForEach(LCRouteLoopMode.allCases) { loop in
                    let isSelected = routeEngine.loopMode == loop
                    Button {
                        routeEngine.loopMode = loop
                    } label: {
                        Label(loop.displayName, systemImage: loop.symbolName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(isSelected ? .white : .primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(
                                isSelected ? Color.blue : Color.primary.opacity(0.08),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            inlineFeedbackSection

            // Primary Route Playback CTAs
            routePrimaryActionButtons
        }
    }

    private var routeActionsMenu: some View {
        Menu {
            Button {
                Task { await routeEngine.removeLastWaypoint() }
            } label: {
                Label("Undo Last Stop", systemImage: "arrow.uturn.backward")
            }
            .disabled(routeEngine.waypoints.isEmpty || routeEngine.isPlaying)

            Button {
                Task { await routeEngine.reverseWaypoints() }
            } label: {
                Label("Reverse Route", systemImage: "arrow.left.arrow.right")
            }
            .disabled(routeEngine.waypoints.count < 2 || routeEngine.isPlaying)

            Divider()

            Button {
                isImportingGPX = true
            } label: {
                Label("Import GPX", systemImage: "square.and.arrow.down")
            }

            Button {
                saveRouteName = defaultRouteName()
                isSaveRouteAlertPresented = true
            } label: {
                Label("Save Route", systemImage: "bookmark")
            }
            .disabled(!routeEngine.hasRoute)

            if routeEngine.hasRoute {
                let exportFile = LCGPXTransferFile(
                    fileName: "\(defaultRouteName()).gpx",
                    data: LCGPXCodec.exportGPX(name: defaultRouteName(), coordinates: routeEngine.routeCoordinates)
                )
                ShareLink(
                    item: exportFile,
                    preview: SharePreview("Export Route GPX", image: Image(systemName: "map"))
                ) {
                    Label("Export GPX", systemImage: "square.and.arrow.up")
                }
            }

            Divider()

            Button(role: .destructive) {
                routeEngine.clearRoute()
            } label: {
                Label("Clear Route", systemImage: "trash")
            }
            .disabled(routeEngine.waypoints.isEmpty && routeEngine.routeCoordinates.isEmpty)
        } label: {
            Image(systemName: "ellipsis.circle.fill")
                .font(.title2)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.primary)
                .frame(width: 36, height: 36)
        }
        .accessibilityLabel("Route Actions")
    }

    private var routePrimaryActionButtons: some View {
        GlassEffectContainer(spacing: 10) {
            if routeEngine.isPlaying || routeEngine.isPaused {
                HStack(spacing: 10) {
                    Button {
                        if routeEngine.isPlaying {
                            routeEngine.pause()
                        } else {
                            routeEngine.resume()
                        }
                    } label: {
                        Label(
                            routeEngine.isPlaying ? "Pause" : "Resume",
                            systemImage: routeEngine.isPlaying ? "pause.fill" : "play.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.blue)
                    .controlSize(.large)

                    Button {
                        Task { await stopAllSimulation() }
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .tint(.red)
                    .controlSize(.large)
                }
            } else {
                Button {
                    Task { await startRoutePlayback() }
                } label: {
                    Label(
                        isStartingRoute ? "Starting Route…" : "Start Route",
                        systemImage: "play.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .tint(.blue)
                .controlSize(.large)
                .disabled(
                    !routeEngine.hasRoute
                        || routeEngine.isCalculatingRoute
                        || isStartingRoute
                        || !signerManager.canRunDeviceTunnelOperation
                )
            }
        }
    }

    // MARK: - Inline Progress & Error Section

    @ViewBuilder
    private var inlineFeedbackSection: some View {
        if isUpdatingLocation || isStartingRoute || (signerManager.isBusy && !signerManager.busyMessage.isEmpty) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(activeProgressMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else if let error = localError ?? routeEngine.errorMessage, !error.isEmpty {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
                Spacer(minLength: 4)
                if !signerManager.canRunDeviceTunnelOperation {
                    Button("Pairing") {
                        pendingDestination = .pairing
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderless)
                }
                Button {
                    localError = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss error")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else if !signerManager.canRunDeviceTunnelOperation {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.top, 1)
                Text(
                    signerManager.deviceTunnelBlockingReason
                        ?? "Pair this device and connect Loopback VPN on Wi-Fi to simulate locations."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                Spacer(minLength: 4)
                Button("Pairing & Loopback") {
                    pendingDestination = .pairing
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.glass)
                .controlSize(.mini)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private var activeProgressMessage: String {
        if !signerManager.busyMessage.isEmpty {
            return signerManager.busyMessage
        }
        if let routeStatus = routeEngine.statusMessage, !routeStatus.isEmpty {
            return routeStatus
        }
        return "Connecting to local loopback tunnel…"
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

    private func handleMapTap(at coordinate: CLLocationCoordinate2D) {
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

    private func handleFavoriteMarkerTap(_ favorite: LCSavedLocation) {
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

    private func selectSavedLocation(_ place: LCSavedLocation, focusCamera shouldFocus: Bool) {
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

    private func applyDirectCoordinateSearch(_ pair: LCCoordinatePair) async {
        isSearchFocused = false
        searchEngine.clearSearch()
        if interactionMode == .route {
            await routeEngine.addWaypoint(pair.clCoordinate)
            focusCamera(on: pair.clCoordinate, spanDelta: 0.012, animated: true)
        } else {
            await selectPin(at: pair.clCoordinate, title: nil, subtitle: nil, focusCamera: true)
        }
    }

    private func selectSearchCompletion(_ completion: MKLocalSearchCompletion) async {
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

    private func submitSearchQuery() async {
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

    private func requestSimulateSelectedPin() {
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

    private func startRoutePlayback() async {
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

    private func stopAllSimulation() async {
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

    private func openSaveOrEditSelectedPin() {
        editingExistingPlace = matchedSavedPlaceForPin
        isSaveLocationSheetPresented = true
    }

    private func copyCoordinates(_ text: String) {
        UIPasteboard.general.string = text
        didCopyCoordinates = true
        toastMessage = "Copied coordinates."
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            didCopyCoordinates = false
        }
    }

    private func recenterMap() {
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

    private func focusCamera(on coordinate: CLLocationCoordinate2D, spanDelta: Double, animated: Bool) {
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

    private func defaultRouteName() -> String {
        if let first = routeEngine.waypoints.first?.name,
           let last = routeEngine.waypoints.last?.name,
           routeEngine.waypoints.count >= 2,
           first != last {
            return "\(first) to \(last)"
        }
        return "Simulated Route"
    }

    private func formatDistance(_ meters: Double) -> String {
        let measurement = Measurement(value: max(0, meters), unit: UnitLength.meters)
        let formatter = MeasurementFormatter()
        formatter.unitOptions = .naturalScale
        formatter.numberFormatter.maximumFractionDigits = 1
        return formatter.string(from: measurement)
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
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

// MARK: - KeyPath Projection for Route Speed Slider

private extension LCLocationRouteEngine {
    var speedKmhProjection: Double {
        get {
            let range = transportMode.speedRangeMps
            let clamped = min(max(speedMps, range.lowerBound), range.upperBound)
            return clamped * 3.6
        }
        set {
            speedMps = newValue / 3.6
        }
    }
}

// MARK: - Map Markers & Status Dot Subviews

private struct ActiveSimulatedLocationMarker: View {
    let isMoving: Bool
    let bearingDegrees: Double

    @State private var isPulsing = false

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.green.opacity(0.28))
                .frame(width: 44, height: 44)
                .scaleEffect(isPulsing ? 1.45 : 0.75)
                .opacity(isPulsing ? 0.0 : 0.85)
                .animation(
                    .easeOut(duration: 1.6).repeatForever(autoreverses: false),
                    value: isPulsing
                )

            Circle()
                .fill(.ultraThinMaterial)
                .frame(width: 28, height: 28)
                .overlay {
                    Circle()
                        .strokeBorder(Color.green.opacity(0.85), lineWidth: 2)
                }

            if isMoving {
                Image(systemName: "location.north.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.green)
                    .rotationEffect(.degrees(bearingDegrees))
            } else {
                Circle()
                    .fill(.green)
                    .frame(width: 14, height: 14)
                    .overlay {
                        Circle()
                            .strokeBorder(.white, lineWidth: 2)
                    }
            }
        }
        .shadow(color: .green.opacity(0.35), radius: 6, y: 2)
        .onAppear {
            isPulsing = true
        }
    }
}

private struct SelectedTargetPinMarker: View {
    let tint: Color
    let symbolName: String

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: symbolName)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(tint, in: Circle())
                .overlay {
                    Circle()
                        .strokeBorder(.white, lineWidth: 2.5)
                }
                .shadow(color: .black.opacity(0.28), radius: 5, y: 2)

            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(.white)
                .frame(width: 3, height: 10)
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
        }
    }
}

private struct PulsingStatusDot: View {
    let color: Color

    @State private var pulse = false

    var body: some View {
        ZStack {
            Circle()
                .fill(color.opacity(0.38))
                .frame(width: 12, height: 12)
                .scaleEffect(pulse ? 1.5 : 0.85)
                .opacity(pulse ? 0.0 : 0.9)
                .animation(.easeOut(duration: 1.4).repeatForever(autoreverses: false), value: pulse)

            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
        }
        .onAppear {
            pulse = true
        }
    }
}
