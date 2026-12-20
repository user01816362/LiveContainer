//
//  LCLocationSettingsView.swift
//  LiveContainerSwiftUI
//
//  Dedicated Location Settings, Saved Places, Saved Routes, Recent History,
//  and GPX Import/Export view (separate from Developer Disk Image management).
//

import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

// MARK: - GPX Transferable & UTType Helpers

extension UTType {
    static var lcGPX: UTType {
        UTType(filenameExtension: "gpx") ?? .xml
    }
}

struct LCGPXTransferFile: Transferable, Sendable {
    let fileName: String
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .lcGPX) { item in
            let sanitizedBase = item.fileName
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-")
            let base = sanitizedBase.isEmpty ? "LiveContainer-Location" : sanitizedBase
            let finalName = base.lowercased().hasSuffix(".gpx") ? base : "\(base).gpx"
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
                .appendingPathComponent(finalName)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try item.data.write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
    }
}

// MARK: - KeyPath Settings Projections on LCLocationStore

private extension LCLocationStore {
    var coordinateFormatProjection: LCCoordinateFormat {
        get { settings.coordinateFormat }
        set { updateSettings { $0.coordinateFormat = newValue } }
    }

    var defaultMapStyleProjection: LCMapDisplayStyle {
        get { settings.defaultMapStyle }
        set { updateSettings { $0.defaultMapStyle = newValue } }
    }

    var realisticElevationProjection: Bool {
        get { settings.realisticElevation3D }
        set { updateSettings { $0.realisticElevation3D = newValue } }
    }

    var naturalGPSDriftProjection: Bool {
        get { settings.naturalGPSDriftEnabled }
        set { updateSettings { $0.naturalGPSDriftEnabled = newValue } }
    }

    var driftRadiusProjection: Double {
        get { settings.driftRadiusMeters }
        set { updateSettings { $0.driftRadiusMeters = newValue } }
    }

    var backgroundRoutePlaybackProjection: Bool {
        get { settings.backgroundKeepAliveForRoutes }
        set { updateSettings { $0.backgroundKeepAliveForRoutes = newValue } }
    }
}

// MARK: - Location Settings View

struct LCLocationSettingsView: View {
    enum SavedPlacesFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case favorites = "Favorites"

        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss

    private let locationStore = LCLocationStore.shared
    private let signerManager = LCSelfSignerManager.shared

    let onSelectLocation: ((LCSavedLocation) -> Void)?
    let onSelectRecent: ((LCRecentLocation) -> Void)?
    let onSelectRoute: ((LCSavedRoute) -> Void)?
    let onImportGPXRoute: ((LCGPXDocument, String) -> Void)?

    @State private var placesFilter: SavedPlacesFilter = .all
    @State private var searchText: String = ""
    @State private var filteredLocations: [LCSavedLocation] = []

    @State private var isAddingPlace = false
    @State private var editingPlace: LCSavedLocation?
    @State private var isImportingGPX = false
    @State private var isConfirmingClearRecents = false
    @State private var toastMessage: String?
    @State private var errorMessage: String?

    init(
        onSelectLocation: ((LCSavedLocation) -> Void)? = nil,
        onSelectRecent: ((LCRecentLocation) -> Void)? = nil,
        onSelectRoute: ((LCSavedRoute) -> Void)? = nil,
        onImportGPXRoute: ((LCGPXDocument, String) -> Void)? = nil
    ) {
        self.onSelectLocation = onSelectLocation
        self.onSelectRecent = onSelectRecent
        self.onSelectRoute = onSelectRoute
        self.onImportGPXRoute = onImportGPXRoute
    }

    var body: some View {
        List {
            if let errorMessage {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .accessibilityHidden(true)
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                        Spacer(minLength: 6)
                        Button {
                            self.errorMessage = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Dismiss error")
                    }
                }
            }

            savedPlacesSection
            if !locationStore.savedRoutes.isEmpty {
                savedRoutesSection
            }
            recentLocationsSection
            mapDisplaySection
            simulationAndDataSection
        }
        .listStyle(.insetGrouped)
        .tint(.blue)
        .scrollBounceBehavior(.basedOnSize)
        .navigationTitle("Location Settings")
        .toolbarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Filter saved places")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isAddingPlace = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add Saved Place")
            }
        }
        .onAppear {
            recomputeFilteredLocations()
        }
        .onChange(of: locationStore.savedLocations) { _, _ in
            recomputeFilteredLocations()
        }
        .onChange(of: placesFilter) { _, _ in
            recomputeFilteredLocations()
        }
        .onChange(of: searchText) { _, _ in
            recomputeFilteredLocations()
        }
        .onChange(of: locationStore.settings.naturalGPSDriftEnabled) { _, _ in
            LCLocationRouteEngine.shared.syncSettingsChange()
        }
        .onChange(of: locationStore.settings.backgroundKeepAliveForRoutes) { _, _ in
            LCLocationRouteEngine.shared.syncSettingsChange()
        }
        .sheet(isPresented: $isAddingPlace) {
            LCSavedLocationEditorSheet { newPlace in
                locationStore.upsertSavedLocation(newPlace)
                toastMessage = "Saved \(newPlace.name)."
            }
        }
        .sheet(item: $editingPlace) { place in
            LCSavedLocationEditorSheet(existingLocation: place) { updated in
                locationStore.upsertSavedLocation(updated)
                toastMessage = "Updated \(updated.name)."
            }
        }
        .fileImporter(
            isPresented: $isImportingGPX,
            allowedContentTypes: [.lcGPX, .xml],
            allowsMultipleSelection: false
        ) { result in
            handleGPXImport(result)
        }
        .confirmationDialog(
            "Clear Recent Locations?",
            isPresented: $isConfirmingClearRecents,
            titleVisibility: .visible
        ) {
            Button("Clear History", role: .destructive) {
                locationStore.clearRecents()
                toastMessage = "Cleared recent locations."
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes your recently simulated location history. Saved places and routes are not affected.")
        }
        .lcToast(message: $toastMessage)
    }

    // MARK: - Saved Places & Favorites

    private var savedPlacesSection: some View {
        let format = locationStore.settings.coordinateFormat
        return Section {
            if !locationStore.savedLocations.isEmpty {
                Picker("Filter", selection: $placesFilter) {
                    ForEach(SavedPlacesFilter.allCases) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            }

            if filteredLocations.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(emptySavedPlacesTitle)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text("Save places from the map or add custom coordinates to jump to them with one tap.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 4)
            } else {
                ForEach(filteredLocations) { place in
                    SavedLocationRow(
                        location: place,
                        formattedCoordinate: LCCoordinateFormat.format(
                            latitude: place.latitude,
                            longitude: place.longitude,
                            style: format
                        ),
                        onSelect: {
                            onSelectLocation?(place)
                            dismiss()
                        },
                        onToggleFavorite: {
                            locationStore.toggleFavorite(id: place.id)
                        }
                    )
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            locationStore.deleteSavedLocation(id: place.id)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }

                        Button {
                            editingPlace = place
                        } label: {
                            Label("Edit", systemImage: "pencil")
                        }
                        .tint(.blue)
                    }
                }
            }

            Button {
                isAddingPlace = true
            } label: {
                Label("Add Saved Place", systemImage: "plus.circle.fill")
                    .font(.subheadline.weight(.medium))
            }
        } header: {
            Text("Saved Places & Favorites")
        }
    }

    private var emptySavedPlacesTitle: String {
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "No matching saved places."
        }
        if placesFilter == .favorites {
            return "No favorite places yet."
        }
        return "No saved places yet."
    }

    // MARK: - Saved Routes

    private var savedRoutesSection: some View {
        Section("Saved Routes") {
            ForEach(locationStore.savedRoutes) { route in
                SavedRouteRow(
                    route: route,
                    onSelect: {
                        onSelectRoute?(route)
                        dismiss()
                    }
                )
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        locationStore.deleteSavedRoute(id: route.id)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
    }

    // MARK: - Recent Locations

    private var recentLocationsSection: some View {
        let format = locationStore.settings.coordinateFormat
        return Section {
            if locationStore.recents.isEmpty {
                Text("Recently simulated places will appear here.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(locationStore.recents) { recent in
                    RecentLocationRow(
                        recent: recent,
                        formattedCoordinate: LCCoordinateFormat.format(
                            latitude: recent.latitude,
                            longitude: recent.longitude,
                            style: format
                        ),
                        onSelect: {
                            onSelectRecent?(recent)
                            dismiss()
                        }
                    )
                }

                Button(role: .destructive) {
                    isConfirmingClearRecents = true
                } label: {
                    Label("Clear History", systemImage: "trash")
                }
            }
        } header: {
            Text("Recent Locations")
        }
    }

    // MARK: - Map & Display Preferences

    private var mapDisplaySection: some View {
        @Bindable var store = locationStore
        return Section("Map & Display Preferences") {
            Picker("Coordinate Format", selection: $store.coordinateFormatProjection) {
                ForEach(LCCoordinateFormat.allCases) { format in
                    Text(format.shortName).tag(format)
                }
            }

            Picker("Default Map Style", selection: $store.defaultMapStyleProjection) {
                ForEach(LCMapDisplayStyle.allCases) { style in
                    Label(style.displayName, systemImage: style.symbolName).tag(style)
                }
            }

            Toggle("3D Realistic Elevation", isOn: $store.realisticElevationProjection)
        }
    }

    // MARK: - Simulation & Data

    private var simulationAndDataSection: some View {
        @Bindable var store = locationStore
        let tools = signerManager.deviceToolsStatus
        return Section {
            Toggle("Natural GPS Drift", isOn: $store.naturalGPSDriftProjection)

            if store.settings.naturalGPSDriftEnabled {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Drift Radius")
                            .font(.subheadline)
                        Spacer()
                        Text(String(format: "%.1f m", store.settings.driftRadiusMeters))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $store.driftRadiusProjection, in: 0.2...10.0, step: 0.2)
                        .accessibilityLabel("Drift Radius")
                }
                .padding(.vertical, 2)
            }

            Toggle("Background Route Playback", isOn: $store.backgroundRoutePlaybackProjection)

            Button {
                isImportingGPX = true
            } label: {
                Label("Import GPX File", systemImage: "square.and.arrow.down")
            }

            if !locationStore.savedLocations.isEmpty {
                let gpxFile = LCGPXTransferFile(
                    fileName: "LiveContainer-Saved-Places.gpx",
                    data: LCGPXCodec.exportWaypointsGPX(locations: locationStore.savedLocations)
                )
                ShareLink(
                    item: gpxFile,
                    preview: SharePreview("Saved Places GPX", image: Image(systemName: "map"))
                ) {
                    Label("Export Saved Places GPX", systemImage: "square.and.arrow.up")
                }
            }

            NavigationLink {
                LCSelfSignerDDIView()
            } label: {
                HStack(spacing: 10) {
                    Label("Developer Disk Image", systemImage: "externaldrive.fill")
                    Spacer(minLength: 8)
                    LCStatusPill(
                        text: tools.ddiMounted ? "Mounted" : "Not Mounted",
                        tint: tools.ddiMounted ? .green : .orange,
                        font: .caption.weight(.semibold),
                        horizontalPadding: 8,
                        verticalPadding: 3
                    )
                }
            }
        } header: {
            Text("Simulation & Data")
        } footer: {
            Text("Natural GPS Drift adds realistic micro-movement around your simulated position. Background Route Playback keeps multi-waypoint routes streaming while the app is in the background.")
        }
    }

    // MARK: - Filtering & Import Actions

    private func recomputeFilteredLocations() {
        let base: [LCSavedLocation]
        switch placesFilter {
        case .all:
            base = locationStore.savedLocations
        case .favorites:
            base = locationStore.favorites
        }

        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if needle.isEmpty {
            filteredLocations = base
        } else {
            filteredLocations = base.filter { place in
                place.name.localizedCaseInsensitiveContains(needle)
                    || place.subtitle.localizedCaseInsensitiveContains(needle)
                    || place.notes.localizedCaseInsensitiveContains(needle)
            }
        }
    }

    private func handleGPXImport(_ result: Result<[URL], any Error>) {
        errorMessage = nil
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
                let fallbackName = url.deletingPathExtension().lastPathComponent
                let resolvedName = doc.name ?? (fallbackName.isEmpty ? "Imported GPX" : fallbackName)

                if doc.trackCoordinates.count >= 2 {
                    if let onImportGPXRoute {
                        onImportGPXRoute(doc, resolvedName)
                        dismiss()
                    } else {
                        LCLocationRouteEngine.shared.loadGPXCoordinates(doc.trackCoordinates, name: resolvedName)
                        if let saved = LCLocationRouteEngine.shared.makeSavedRoute(name: resolvedName) {
                            locationStore.upsertSavedRoute(saved)
                        }
                        toastMessage = "Imported GPX route \"\(resolvedName)\"."
                    }
                } else if !doc.waypoints.isEmpty {
                    for waypoint in doc.waypoints {
                        let place = LCSavedLocation(
                            name: waypoint.name,
                            latitude: waypoint.latitude,
                            longitude: waypoint.longitude,
                            isFavorite: false
                        )
                        locationStore.upsertSavedLocation(place)
                    }
                    toastMessage = "Imported \(doc.waypoints.count) waypoint(s) into Saved Places."
                } else if let first = doc.trackCoordinates.first {
                    let place = LCSavedLocation(
                        name: resolvedName,
                        latitude: first.latitude,
                        longitude: first.longitude,
                        isFavorite: false
                    )
                    locationStore.upsertSavedLocation(place)
                    toastMessage = "Imported \"\(resolvedName)\" into Saved Places."
                }
            } catch {
                errorMessage = error.localizedDescription
            }

        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Unary Row Views

private struct SavedLocationRow: View {
    let location: LCSavedLocation
    let formattedCoordinate: String
    let onSelect: () -> Void
    let onToggleFavorite: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onSelect) {
                HStack(spacing: 12) {
                    Image(systemName: location.symbolName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(location.tagColor.color, in: Circle())
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(location.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if !location.subtitle.isEmpty {
                            Text(location.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Text(formattedCoordinate)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onToggleFavorite) {
                Image(systemName: location.isFavorite ? "star.fill" : "star")
                    .font(.body)
                    .foregroundStyle(location.isFavorite ? .yellow : .secondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(location.isFavorite ? "Remove \(location.name) from Favorites" : "Add \(location.name) to Favorites")
        }
        .padding(.vertical, 2)
    }
}

private struct SavedRouteRow: View {
    let route: LCSavedRoute
    let onSelect: () -> Void

    private var formattedDistance: String {
        let measurement = Measurement(value: route.totalDistanceMeters, unit: UnitLength.meters)
        let formatter = MeasurementFormatter()
        formatter.unitOptions = .naturalScale
        formatter.numberFormatter.maximumFractionDigits = 1
        return formatter.string(from: measurement)
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onSelect) {
                HStack(spacing: 12) {
                    Image(systemName: route.transportMode.symbolName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(.blue, in: Circle())
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(route.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text("\(route.waypoints.count) stops · \(formattedDistance) · \(route.loopMode.displayName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            let gpxFile = LCGPXTransferFile(
                fileName: "\(route.name).gpx",
                data: LCGPXCodec.exportGPX(name: route.name, coordinates: route.coordinates)
            )
            ShareLink(
                item: gpxFile,
                preview: SharePreview(route.name, image: Image(systemName: "point.topleft.down.curvedto.point.bottomright.up"))
            ) {
                Image(systemName: "square.and.arrow.up")
                    .font(.subheadline)
                    .foregroundStyle(.blue)
                    .frame(width: 36, height: 36)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Export \(route.name) as GPX")
        }
        .padding(.vertical, 2)
    }
}

private struct RecentLocationRow: View {
    let recent: LCRecentLocation
    let formattedCoordinate: String
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 12) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.blue)
                    .frame(width: 32, height: 32)
                    .background(Color.blue.opacity(0.14), in: Circle())
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(recent.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(recent.simulatedAt, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }

                    if !recent.subtitle.isEmpty {
                        Text(recent.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Text(formattedCoordinate)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
    }
}
