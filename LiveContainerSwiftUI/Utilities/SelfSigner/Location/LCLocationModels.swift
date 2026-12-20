//
//  LCLocationModels.swift
//  LiveContainerSwiftUI
//
//  Core data models, coordinate formatting/parsing, map display styles,
//  and persistent settings for Location Simulation.
//

import CoreLocation
import Foundation
import MapKit
import SwiftUI

// MARK: - Coordinate Pair

nonisolated struct LCCoordinatePair: Codable, Hashable, Sendable {
    var latitude: Double
    var longitude: Double

    init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    init(_ coord: CLLocationCoordinate2D) {
        self.latitude = coord.latitude
        self.longitude = coord.longitude
    }

    var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var clLocation: CLLocation {
        CLLocation(latitude: latitude, longitude: longitude)
    }

    var isValid: Bool {
        latitude.isFinite
            && longitude.isFinite
            && (-90.0...90.0).contains(latitude)
            && (-180.0...180.0).contains(longitude)
    }

    func distance(to other: LCCoordinatePair) -> CLLocationDistance {
        clLocation.distance(from: other.clLocation)
    }

    /// Initial forward azimuth in degrees `[0, 360)` from `self` toward `other`.
    func bearing(to other: LCCoordinatePair) -> Double {
        let lat1 = latitude * .pi / 180.0
        let lon1 = longitude * .pi / 180.0
        let lat2 = other.latitude * .pi / 180.0
        let lon2 = other.longitude * .pi / 180.0
        let dLon = lon2 - lon1

        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let radians = atan2(y, x)
        let degrees = radians * 180.0 / .pi
        return (degrees.truncatingRemainder(dividingBy: 360.0) + 360.0)
            .truncatingRemainder(dividingBy: 360.0)
    }

    /// Returns the coordinate displaced by `distanceMeters` along `bearingDegrees` on a sphere.
    func offset(distanceMeters: Double, bearingDegrees: Double) -> LCCoordinatePair {
        guard distanceMeters != 0 else { return self }
        let earthRadius = 6_371_000.0
        let angularDistance = distanceMeters / earthRadius
        let bearing = bearingDegrees * .pi / 180.0
        let lat1 = latitude * .pi / 180.0
        let lon1 = longitude * .pi / 180.0

        let lat2 = asin(
            sin(lat1) * cos(angularDistance)
                + cos(lat1) * sin(angularDistance) * cos(bearing)
        )
        let lon2 = lon1 + atan2(
            sin(bearing) * sin(angularDistance) * cos(lat1),
            cos(angularDistance) - sin(lat1) * sin(lat2)
        )

        var lonDeg = lon2 * 180.0 / .pi
        lonDeg = (lonDeg + 540.0).truncatingRemainder(dividingBy: 360.0) - 180.0
        let latDeg = max(-90.0, min(90.0, lat2 * 180.0 / .pi))
        return LCCoordinatePair(latitude: latDeg, longitude: lonDeg)
    }
}

// MARK: - Tag Colors

nonisolated enum LCLocationTagColor: String, Codable, CaseIterable, Identifiable, Sendable {
    case blue
    case teal
    case green
    case orange
    case red
    case purple
    case pink
    case indigo

    var id: String { rawValue }

    var color: Color {
        switch self {
        case .blue: .blue
        case .teal: .teal
        case .green: .green
        case .orange: .orange
        case .red: .red
        case .purple: .purple
        case .pink: .pink
        case .indigo: .indigo
        }
    }

    var displayName: String {
        switch self {
        case .blue: "Blue"
        case .teal: "Teal"
        case .green: "Green"
        case .orange: "Orange"
        case .red: "Red"
        case .purple: "Purple"
        case .pink: "Pink"
        case .indigo: "Indigo"
        }
    }
}

// MARK: - Saved & Recent Locations

nonisolated struct LCSavedLocation: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var name: String
    var subtitle: String
    var latitude: Double
    var longitude: Double
    var symbolName: String
    var tagColor: LCLocationTagColor
    var isFavorite: Bool
    var notes: String
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        subtitle: String = "",
        latitude: Double,
        longitude: Double,
        symbolName: String = "mappin.circle.fill",
        tagColor: LCLocationTagColor = .blue,
        isFavorite: Bool = false,
        notes: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.latitude = latitude
        self.longitude = longitude
        self.symbolName = symbolName
        self.tagColor = tagColor
        self.isFavorite = isFavorite
        self.notes = notes
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    var coordinate: LCCoordinatePair {
        LCCoordinatePair(latitude: latitude, longitude: longitude)
    }

    var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

nonisolated struct LCRecentLocation: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var name: String
    var subtitle: String
    var latitude: Double
    var longitude: Double
    var simulatedAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        subtitle: String = "",
        latitude: Double,
        longitude: Double,
        simulatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.latitude = latitude
        self.longitude = longitude
        self.simulatedAt = simulatedAt
    }

    var coordinate: LCCoordinatePair {
        LCCoordinatePair(latitude: latitude, longitude: longitude)
    }

    var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

// MARK: - Route Models

nonisolated enum LCRouteTransportMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case walking
    case cycling
    case driving

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .walking: "Walk"
        case .cycling: "Cycle"
        case .driving: "Drive"
        }
    }

    var symbolName: String {
        switch self {
        case .walking: "figure.walk"
        case .cycling: "bicycle"
        case .driving: "car.fill"
        }
    }

    /// Default simulation speed in meters per second.
    var defaultSpeedMps: Double {
        switch self {
        case .walking: 1.4
        case .cycling: 4.5
        case .driving: 13.9
        }
    }

    /// Default simulation speed in kilometers per hour.
    var defaultSpeedKmh: Double {
        defaultSpeedMps * 3.6
    }

    var speedRangeMps: ClosedRange<Double> {
        switch self {
        case .walking: 0.5...3.5
        case .cycling: 1.5...12.0
        case .driving: 3.0...40.0
        }
    }

    var mkTransportType: MKDirectionsTransportType {
        switch self {
        case .walking: .walking
        case .cycling: .cycling
        case .driving: .automobile
        }
    }
}

nonisolated enum LCRouteLoopMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case once
    case roundTrip
    case loop

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .once: "Once"
        case .roundTrip: "Round Trip"
        case .loop: "Loop"
        }
    }

    var symbolName: String {
        switch self {
        case .once: "arrow.right"
        case .roundTrip: "arrow.left.arrow.right"
        case .loop: "repeat"
        }
    }
}

nonisolated struct LCRouteWaypoint: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var name: String
    var latitude: Double
    var longitude: Double

    init(
        id: UUID = UUID(),
        name: String,
        latitude: Double,
        longitude: Double
    ) {
        self.id = id
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
    }

    init(
        id: UUID = UUID(),
        name: String,
        coordinate: CLLocationCoordinate2D
    ) {
        self.id = id
        self.name = name
        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude
    }

    var coordinate: LCCoordinatePair {
        LCCoordinatePair(latitude: latitude, longitude: longitude)
    }

    var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

nonisolated struct LCSavedRoute: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var name: String
    var waypoints: [LCRouteWaypoint]
    var coordinates: [LCCoordinatePair]
    var transportMode: LCRouteTransportMode
    var speedMps: Double
    var loopMode: LCRouteLoopMode
    var totalDistanceMeters: Double
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        waypoints: [LCRouteWaypoint],
        coordinates: [LCCoordinatePair],
        transportMode: LCRouteTransportMode = .walking,
        speedMps: Double = LCRouteTransportMode.walking.defaultSpeedMps,
        loopMode: LCRouteLoopMode = .once,
        totalDistanceMeters: Double = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.waypoints = waypoints
        self.coordinates = coordinates
        self.transportMode = transportMode
        self.speedMps = speedMps
        self.loopMode = loopMode
        self.totalDistanceMeters = totalDistanceMeters
        self.createdAt = createdAt
    }
}

// MARK: - Coordinate Formatting & Parsing

nonisolated enum LCCoordinateFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case decimalDegrees
    case dms

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .decimalDegrees: "Decimal (37.33460, -122.00900)"
        case .dms: "DMS (37°20'04.6\"N)"
        }
    }

    var shortName: String {
        switch self {
        case .decimalDegrees: "Decimal"
        case .dms: "DMS"
        }
    }

    static func format(latitude: Double, longitude: Double, style: LCCoordinateFormat) -> String {
        switch style {
        case .decimalDegrees:
            return String(format: "%.5f, %.5f", latitude, longitude)
        case .dms:
            let latString = formatDMSComponent(latitude, positive: "N", negative: "S")
            let lonString = formatDMSComponent(longitude, positive: "E", negative: "W")
            return "\(latString) \(lonString)"
        }
    }

    /// Parses decimal degree pairs, DMS coordinates, and Apple/Google Maps share URLs.
    static func parseCoordinates(from raw: String) -> LCCoordinatePair? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let fromURL = parseMapsURL(trimmed) {
            return fromURL
        }
        if let fromDMS = parseDMS(trimmed) {
            return fromDMS
        }
        if let fromDecimal = parseDecimalDegrees(trimmed) {
            return fromDecimal
        }
        return nil
    }

    // MARK: Private Formatting & Parsing Helpers

    private static func formatDMSComponent(_ value: Double, positive: String, negative: String) -> String {
        let hemisphere = value >= 0 ? positive : negative
        let absVal = abs(value)
        var degrees = Int(absVal)
        let minutesFloat = (absVal - Double(degrees)) * 60.0
        var minutes = Int(minutesFloat)
        var seconds = (minutesFloat - Double(minutes)) * 60.0

        // Round seconds to 1 decimal place and carry overflows cleanly.
        seconds = (seconds * 10.0).rounded() / 10.0
        if seconds >= 60.0 {
            seconds -= 60.0
            minutes += 1
        }
        if minutes >= 60 {
            minutes -= 60
            degrees += 1
        }

        return String(format: "%d°%02d'%04.1f\"%@", degrees, minutes, seconds, hemisphere)
    }

    private static func validatedPair(lat: Double, lon: Double) -> LCCoordinatePair? {
        let pair = LCCoordinatePair(latitude: lat, longitude: lon)
        return pair.isValid ? pair : nil
    }

    private static func parseMapsURL(_ input: String) -> LCCoordinatePair? {
        let lower = input.lowercased()
        let looksLikeURL = lower.contains("://")
            || lower.hasPrefix("geo:")
            || lower.contains("maps.apple.com")
            || lower.contains("maps.google.")
            || lower.contains("google.com/maps")
        guard looksLikeURL else { return nil }

        // Extract first URL-like token if embedded in a share sheet sentence.
        let urlCandidate: String
        if let range = input.range(of: #"(?:https?|maps|geo):[^\s]+"#, options: .regularExpression) {
            urlCandidate = String(input[range])
        } else {
            urlCandidate = input
        }

        // Handle geo:lat,lon
        if urlCandidate.lowercased().hasPrefix("geo:") {
            let body = String(urlCandidate.dropFirst(4))
                .split(separator: ";", maxSplits: 1).first
                .map(String.init) ?? ""
            let stripped = body.split(separator: "?", maxSplits: 1).first.map(String.init) ?? body
            if let pair = parseDecimalPairFragment(stripped) {
                return pair
            }
        }

        // Check query parameters used by Apple Maps and Google Maps.
        if let components = URLComponents(string: urlCandidate),
           let queryItems = components.queryItems {
            let preferredKeys = ["ll", "coordinate", "sll", "center", "q", "query", "daddr", "saddr"]
            for key in preferredKeys {
                if let value = queryItems.first(where: { $0.name.lowercased() == key })?.value {
                    if let pair = parseDecimalPairFragment(value) {
                        return pair
                    }
                }
            }
        }

        // Google Maps `/@lat,lon,zoom` pattern.
        if let match = firstRegexCaptures(
            in: urlCandidate,
            pattern: #"@(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)"#
        ), match.count == 2,
           let lat = Double(match[0]),
           let lon = Double(match[1]),
           let pair = validatedPair(lat: lat, lon: lon) {
            return pair
        }

        // Google Maps `!3dLAT!4dLON` embedded pin pattern.
        if let match = firstRegexCaptures(
            in: urlCandidate,
            pattern: #"!3d(-?\d+(?:\.\d+)?)!4d(-?\d+(?:\.\d+)?)"#
        ), match.count == 2,
           let lat = Double(match[0]),
           let lon = Double(match[1]),
           let pair = validatedPair(lat: lat, lon: lon) {
            return pair
        }

        return nil
    }

    private static func parseDecimalPairFragment(_ fragment: String) -> LCCoordinatePair? {
        let cleaned = fragment
            .replacingOccurrences(of: "loc:", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = firstRegexCaptures(
            in: cleaned,
            pattern: #"(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)"#
        ), match.count == 2,
              let lat = Double(match[0]),
              let lon = Double(match[1]) else {
            return nil
        }
        return validatedPair(lat: lat, lon: lon)
    }

    private static func parseDMS(_ input: String) -> LCCoordinatePair? {
        // Normalize curly/prime characters to standard ASCII markers.
        let normalized = input
            .replacingOccurrences(of: "º", with: "°")
            .replacingOccurrences(of: "′", with: "'")
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "″", with: "\"")
            .replacingOccurrences(of: "”", with: "\"")
            .replacingOccurrences(of: "“", with: "\"")
            .replacingOccurrences(of: "''", with: "\"")

        guard normalized.contains("°") else { return nil }

        // Matches optional leading hemisphere, degrees, minutes, optional seconds, optional trailing hemisphere.
        let tokenPattern = #"(?:([NSEWnsew])\s*)?(-?\d+(?:\.\d+)?)\s*°(?:\s*(\d+(?:\.\d+)?)\s*')?(?:\s*(\d+(?:\.\d+)?)\s*"?)?(?:\s*([NSEWnsew]))?"#
        let matches = allRegexCaptures(in: normalized, pattern: tokenPattern)
        guard matches.count == 2 else { return nil }

        guard let first = dmsComponentValue(captures: matches[0]),
              let second = dmsComponentValue(captures: matches[1]) else {
            return nil
        }

        // Respect explicit N/S vs E/W if provided in swapped order.
        if let h1 = first.hemisphere, let h2 = second.hemisphere {
            let firstIsLat = (h1 == "N" || h1 == "S")
            let secondIsLon = (h2 == "E" || h2 == "W")
            let firstIsLon = (h1 == "E" || h1 == "W")
            let secondIsLat = (h2 == "N" || h2 == "S")
            if firstIsLat && secondIsLon {
                return validatedPair(lat: first.value, lon: second.value)
            } else if firstIsLon && secondIsLat {
                return validatedPair(lat: second.value, lon: first.value)
            } else {
                return nil
            }
        }

        return validatedPair(lat: first.value, lon: second.value)
    }

    private static func dmsComponentValue(captures: [String?]) -> (value: Double, hemisphere: String?)? {
        guard captures.count >= 5,
              let degText = captures[1],
              let degrees = Double(degText) else {
            return nil
        }
        let minutes = captures[2].flatMap(Double.init) ?? 0.0
        let seconds = captures[3].flatMap(Double.init) ?? 0.0
        guard (0.0..<60.0).contains(minutes), (0.0..<60.0).contains(seconds) else {
            return nil
        }

        let hemi = (captures[4] ?? captures[0])?.uppercased()
        let sign: Double
        if let hemi {
            sign = (hemi == "S" || hemi == "W") ? -1.0 : 1.0
        } else {
            sign = degrees < 0 ? -1.0 : 1.0
        }
        let magnitude = abs(degrees) + (minutes / 60.0) + (seconds / 3600.0)
        return (sign * magnitude, hemi)
    }

    private static func parseDecimalDegrees(_ input: String) -> LCCoordinatePair? {
        // Strip optional surrounding parentheses or brackets.
        let cleaned = input
            .trimmingCharacters(in: CharacterSet(charactersIn: "()[]{} \t\n\r"))
            .replacingOccurrences(of: "º", with: "°")

        let pattern = #"^\s*([NSns])?\s*([+-]?\d+(?:\.\d+)?)\s*°?\s*([NSns])?\s*(?:[,;/]|\s+)\s*([EWew])?\s*([+-]?\d+(?:\.\d+)?)\s*°?\s*([EWew])?\s*$"#
        guard let captures = firstRegexOptionalCaptures(in: cleaned, pattern: pattern),
              captures.count == 6,
              let latRaw = captures[1].flatMap(Double.init),
              let lonRaw = captures[4].flatMap(Double.init) else {
            return nil
        }

        let latHemi = (captures[0] ?? captures[2])?.uppercased()
        let lonHemi = (captures[3] ?? captures[5])?.uppercased()

        var lat = latRaw
        if let latHemi {
            lat = (latHemi == "S") ? -abs(latRaw) : abs(latRaw)
        }
        var lon = lonRaw
        if let lonHemi {
            lon = (lonHemi == "W") ? -abs(lonRaw) : abs(lonRaw)
        }

        return validatedPair(lat: lat, lon: lon)
    }

    private static func firstRegexCaptures(in text: String, pattern: String) -> [String]? {
        guard let optional = firstRegexOptionalCaptures(in: text, pattern: pattern) else {
            return nil
        }
        let unwrapped = optional.compactMap { $0 }
        return unwrapped.count == optional.count ? unwrapped : nil
    }

    private static func firstRegexOptionalCaptures(in text: String, pattern: String) -> [String?]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return nil
        }
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else {
            return nil
        }
        return (1..<match.numberOfRanges).map { idx in
            let r = match.range(at: idx)
            guard r.location != NSNotFound else { return nil }
            return nsText.substring(with: r)
        }
    }

    private static func allRegexCaptures(in text: String, pattern: String) -> [[String?]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return []
        }
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        return regex.matches(in: text, options: [], range: range).map { match in
            (1..<match.numberOfRanges).map { idx in
                let r = match.range(at: idx)
                guard r.location != NSNotFound else { return nil }
                return nsText.substring(with: r)
            }
        }
    }
}

// MARK: - Map Display Style

nonisolated enum LCMapDisplayStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case standard
    case imagery
    case hybrid

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .standard: "Standard"
        case .imagery: "Satellite"
        case .hybrid: "Hybrid"
        }
    }

    var symbolName: String {
        switch self {
        case .standard: "map"
        case .imagery: "globe.americas.fill"
        case .hybrid: "square.stack.3d.up.fill"
        }
    }

    func mapStyle(realisticElevation: Bool) -> MapStyle {
        let elevation: MapStyle.Elevation = realisticElevation ? .realistic : .flat
        switch self {
        case .standard:
            return .standard(elevation: elevation)
        case .imagery:
            return .imagery(elevation: elevation)
        case .hybrid:
            return .hybrid(elevation: elevation)
        }
    }
}

// MARK: - Simulation Settings & Store Snapshot

nonisolated struct LCLocationSimulationSettings: Codable, Equatable, Sendable {
    var coordinateFormat: LCCoordinateFormat = .decimalDegrees
    var defaultMapStyle: LCMapDisplayStyle = .standard
    var realisticElevation3D: Bool = true
    var naturalGPSDriftEnabled: Bool = false
    var driftRadiusMeters: Double = 1.2
    var backgroundKeepAliveForRoutes: Bool = true

    init(
        coordinateFormat: LCCoordinateFormat = .decimalDegrees,
        defaultMapStyle: LCMapDisplayStyle = .standard,
        realisticElevation3D: Bool = true,
        naturalGPSDriftEnabled: Bool = false,
        driftRadiusMeters: Double = 1.2,
        backgroundKeepAliveForRoutes: Bool = true
    ) {
        self.coordinateFormat = coordinateFormat
        self.defaultMapStyle = defaultMapStyle
        self.realisticElevation3D = realisticElevation3D
        self.naturalGPSDriftEnabled = naturalGPSDriftEnabled
        self.driftRadiusMeters = driftRadiusMeters
        self.backgroundKeepAliveForRoutes = backgroundKeepAliveForRoutes
    }

    enum CodingKeys: String, CodingKey {
        case coordinateFormat
        case defaultMapStyle
        case realisticElevation3D
        case naturalGPSDriftEnabled
        case driftRadiusMeters
        case backgroundKeepAliveForRoutes
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        coordinateFormat = try container.decodeIfPresent(LCCoordinateFormat.self, forKey: .coordinateFormat) ?? .decimalDegrees
        defaultMapStyle = try container.decodeIfPresent(LCMapDisplayStyle.self, forKey: .defaultMapStyle) ?? .standard
        realisticElevation3D = try container.decodeIfPresent(Bool.self, forKey: .realisticElevation3D) ?? true
        naturalGPSDriftEnabled = try container.decodeIfPresent(Bool.self, forKey: .naturalGPSDriftEnabled) ?? false
        driftRadiusMeters = try container.decodeIfPresent(Double.self, forKey: .driftRadiusMeters) ?? 1.2
        backgroundKeepAliveForRoutes = try container.decodeIfPresent(Bool.self, forKey: .backgroundKeepAliveForRoutes) ?? true
    }
}

nonisolated struct LCLocationStoreSnapshot: Codable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = currentSchemaVersion
    var savedLocations: [LCSavedLocation] = []
    var recents: [LCRecentLocation] = []
    var savedRoutes: [LCSavedRoute] = []
    var settings: LCLocationSimulationSettings = LCLocationSimulationSettings()

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case savedLocations
        case recents
        case savedRoutes
        case settings
    }

    init(
        schemaVersion: Int = currentSchemaVersion,
        savedLocations: [LCSavedLocation] = [],
        recents: [LCRecentLocation] = [],
        savedRoutes: [LCSavedRoute] = [],
        settings: LCLocationSimulationSettings = LCLocationSimulationSettings()
    ) {
        self.schemaVersion = schemaVersion
        self.savedLocations = savedLocations
        self.recents = recents
        self.savedRoutes = savedRoutes
        self.settings = settings
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        savedLocations = try container.decodeIfPresent([LCSavedLocation].self, forKey: .savedLocations) ?? []
        recents = try container.decodeIfPresent([LCRecentLocation].self, forKey: .recents) ?? []
        savedRoutes = try container.decodeIfPresent([LCSavedRoute].self, forKey: .savedRoutes) ?? []
        settings = try container.decodeIfPresent(LCLocationSimulationSettings.self, forKey: .settings) ?? LCLocationSimulationSettings()
    }
}
