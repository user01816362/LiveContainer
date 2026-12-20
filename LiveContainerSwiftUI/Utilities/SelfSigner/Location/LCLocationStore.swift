//
//  LCLocationStore.swift
//  LiveContainerSwiftUI
//
//  Persistent store for saved locations, favorites, recents, saved routes,
//  and location simulation settings.
//

import CoreLocation
import Foundation
import Observation

@MainActor
@Observable
final class LCLocationStore {
    static let shared = LCLocationStore()

    private static let maxRecentCount = 30
    private static let recentDeduplicationMeters = 50.0

    private(set) var savedLocations: [LCSavedLocation] = []
    private(set) var recents: [LCRecentLocation] = []
    private(set) var savedRoutes: [LCSavedRoute] = []
    private(set) var settings: LCLocationSimulationSettings = LCLocationSimulationSettings()

    var favorites: [LCSavedLocation] {
        savedLocations
            .filter(\.isFavorite)
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    private init() {
        loadFromDisk()
    }

    // MARK: - Saved Locations CRUD

    func upsertSavedLocation(_ location: LCSavedLocation) {
        guard location.coordinate.isValid else { return }

        var updated = location
        updated.updatedAt = Date()

        if let index = savedLocations.firstIndex(where: { $0.id == updated.id }) {
            updated.createdAt = savedLocations[index].createdAt
            savedLocations[index] = updated
        } else {
            savedLocations.insert(updated, at: 0)
        }
        persistToDisk()
    }

    func toggleFavorite(id: UUID) {
        guard let index = savedLocations.firstIndex(where: { $0.id == id }) else { return }
        savedLocations[index].isFavorite.toggle()
        savedLocations[index].updatedAt = Date()
        persistToDisk()
    }

    func deleteSavedLocation(id: UUID) {
        let before = savedLocations.count
        savedLocations.removeAll { $0.id == id }
        if savedLocations.count != before {
            persistToDisk()
        }
    }

    func findSavedLocation(
        near coordinate: CLLocationCoordinate2D,
        thresholdMeters: Double = 35
    ) -> LCSavedLocation? {
        let target = LCCoordinatePair(coordinate)
        guard target.isValid else { return nil }

        var bestMatch: LCSavedLocation?
        var bestDistance = thresholdMeters

        for location in savedLocations {
            let distance = location.coordinate.distance(to: target)
            if distance <= bestDistance {
                bestDistance = distance
                bestMatch = location
            }
        }
        return bestMatch
    }

    // MARK: - Recents

    func recordRecent(name: String, subtitle: String, latitude: Double, longitude: Double) {
        let pair = LCCoordinatePair(latitude: latitude, longitude: longitude)
        guard pair.isValid else { return }

        recents.removeAll { existing in
            existing.coordinate.distance(to: pair) <= Self.recentDeduplicationMeters
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty
            ? LCCoordinateFormat.format(latitude: latitude, longitude: longitude, style: settings.coordinateFormat)
            : trimmedName

        let entry = LCRecentLocation(
            name: resolvedName,
            subtitle: subtitle.trimmingCharacters(in: .whitespacesAndNewlines),
            latitude: latitude,
            longitude: longitude,
            simulatedAt: Date()
        )
        recents.insert(entry, at: 0)
        if recents.count > Self.maxRecentCount {
            recents.removeSubrange(Self.maxRecentCount...)
        }
        persistToDisk()
    }

    func clearRecents() {
        guard !recents.isEmpty else { return }
        recents.removeAll()
        persistToDisk()
    }

    // MARK: - Saved Routes CRUD

    func upsertSavedRoute(_ route: LCSavedRoute) {
        if let index = savedRoutes.firstIndex(where: { $0.id == route.id }) {
            savedRoutes[index] = route
        } else {
            savedRoutes.insert(route, at: 0)
        }
        persistToDisk()
    }

    func deleteSavedRoute(id: UUID) {
        let before = savedRoutes.count
        savedRoutes.removeAll { $0.id == id }
        if savedRoutes.count != before {
            persistToDisk()
        }
    }

    // MARK: - Settings

    func updateSettings(_ mutate: (inout LCLocationSimulationSettings) -> Void) {
        var copy = settings
        mutate(&copy)
        copy.driftRadiusMeters = min(15.0, max(0.2, copy.driftRadiusMeters))
        guard copy != settings else { return }
        settings = copy
        persistToDisk()
    }

    // MARK: - JSON Export / Import

    func exportAllJSONData() throws -> Data {
        let snapshot = makeSnapshot()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(snapshot)
    }

    @discardableResult
    func importJSONData(_ data: Data) throws -> Int {
        let snapshot = try decodeSnapshot(from: data)
        var importedCount = 0

        for location in snapshot.savedLocations where location.coordinate.isValid {
            if let index = savedLocations.firstIndex(where: { $0.id == location.id }) {
                savedLocations[index] = location
            } else {
                savedLocations.append(location)
            }
            importedCount += 1
        }

        for route in snapshot.savedRoutes where route.coordinates.count >= 2 {
            if let index = savedRoutes.firstIndex(where: { $0.id == route.id }) {
                savedRoutes[index] = route
            } else {
                savedRoutes.append(route)
            }
            importedCount += 1
        }

        for recent in snapshot.recents where recent.coordinate.isValid {
            let duplicate = recents.contains {
                $0.id == recent.id || $0.coordinate.distance(to: recent.coordinate) <= Self.recentDeduplicationMeters
            }
            if !duplicate {
                recents.append(recent)
            }
        }
        recents.sort { $0.simulatedAt > $1.simulatedAt }
        if recents.count > Self.maxRecentCount {
            recents.removeSubrange(Self.maxRecentCount...)
        }

        persistToDisk()
        return importedCount
    }

    // MARK: - Atomic Persistence

    private static var storeFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("SelfSigner", isDirectory: true)
            .appendingPathComponent("location_store.json", isDirectory: false)
    }

    private func makeSnapshot() -> LCLocationStoreSnapshot {
        LCLocationStoreSnapshot(
            schemaVersion: LCLocationStoreSnapshot.currentSchemaVersion,
            savedLocations: savedLocations,
            recents: recents,
            savedRoutes: savedRoutes,
            settings: settings
        )
    }

    private func decodeSnapshot(from data: Data) throws -> LCLocationStoreSnapshot {
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        if let decoded = try? isoDecoder.decode(LCLocationStoreSnapshot.self, from: data) {
            return decoded
        }

        let fallbackDecoder = JSONDecoder()
        return try fallbackDecoder.decode(LCLocationStoreSnapshot.self, from: data)
    }

    private func loadFromDisk() {
        let fileURL = Self.storeFileURL
        guard let data = try? Data(contentsOf: fileURL),
              let snapshot = try? decodeSnapshot(from: data) else {
            return
        }

        savedLocations = snapshot.savedLocations.filter { $0.coordinate.isValid }
        recents = Array(
            snapshot.recents
                .filter { $0.coordinate.isValid }
                .sorted { $0.simulatedAt > $1.simulatedAt }
                .prefix(Self.maxRecentCount)
        )
        savedRoutes = snapshot.savedRoutes
        settings = snapshot.settings
    }

    private func persistToDisk() {
        let fileURL = Self.storeFileURL
        let directory = fileURL.deletingLastPathComponent()

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(makeSnapshot())
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            // Persistence failures should not crash UI interaction.
        }
    }
}
