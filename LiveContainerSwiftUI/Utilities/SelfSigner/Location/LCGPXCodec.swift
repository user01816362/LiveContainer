//
//  LCGPXCodec.swift
//  LiveContainerSwiftUI
//
//  Pure Foundation GPX 1.0/1.1 importer (XMLParser + Douglas-Peucker simplification)
//  and GPX 1.1 exporter for routes and saved waypoints.
//

import Foundation

nonisolated struct LCGPXDocument: Sendable, Equatable {
    var name: String?
    var trackCoordinates: [LCCoordinatePair]
    var waypoints: [LCRouteWaypoint]
    var originalPointCount: Int
}

nonisolated enum LCGPXError: LocalizedError, Sendable {
    case invalidXML(String)
    case noCoordinatesFound

    var errorDescription: String? {
        switch self {
        case .invalidXML(let detail):
            return "Unable to parse GPX file: \(detail)"
        case .noCoordinatesFound:
            return "The GPX file does not contain any valid track, route, or waypoint coordinates."
        }
    }
}

nonisolated enum LCGPXCodec: Sendable {
    static let defaultMaxTrackPoints = 1_500

    // MARK: - Import (GPX 1.0 / 1.1)

    static func parseGPX(
        data: Data,
        maxTrackPoints: Int = defaultMaxTrackPoints
    ) throws -> LCGPXDocument {
        let delegate = GPXParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false

        let succeeded = parser.parse()
        if !succeeded {
            if let error = parser.parserError {
                throw LCGPXError.invalidXML(error.localizedDescription)
            }
            throw LCGPXError.invalidXML("Malformed XML structure.")
        }

        let rawTrack: [LCCoordinatePair]
        if !delegate.trackPoints.isEmpty {
            rawTrack = delegate.trackPoints
        } else if !delegate.routePoints.isEmpty {
            rawTrack = delegate.routePoints
        } else if !delegate.waypoints.isEmpty {
            rawTrack = delegate.waypoints.map(\.coordinate)
        } else {
            throw LCGPXError.noCoordinatesFound
        }

        let deduplicated = deduplicateConsecutive(rawTrack)
        guard !deduplicated.isEmpty else {
            throw LCGPXError.noCoordinatesFound
        }

        let limit = max(2, maxTrackPoints)
        let simplified = simplifyTrack(deduplicated, maxPoints: limit)

        return LCGPXDocument(
            name: delegate.resolvedName,
            trackCoordinates: simplified,
            waypoints: delegate.waypoints,
            originalPointCount: rawTrack.count
        )
    }

    // MARK: - Export (GPX 1.1)

    static func exportGPX(name: String, coordinates: [LCCoordinatePair]) -> Data {
        let safeName = xmlEscape(name.isEmpty ? "Simulated Route" : name)
        let timestamp = ISO8601DateFormatter().string(from: Date())

        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<gpx version="1.1" creator="LiveContainer" xmlns="http://www.topografix.com/GPX/1/1">"#,
            "  <metadata>",
            "    <name>\(safeName)</name>",
            "    <time>\(timestamp)</time>",
            "  </metadata>",
            "  <trk>",
            "    <name>\(safeName)</name>",
            "    <trkseg>"
        ]

        for coord in coordinates where coord.isValid {
            let lat = String(format: "%.6f", coord.latitude)
            let lon = String(format: "%.6f", coord.longitude)
            lines.append(#"      <trkpt lat="\#(lat)" lon="\#(lon)" />"#)
        }

        lines.append("    </trkseg>")
        lines.append("  </trk>")
        lines.append("</gpx>")
        lines.append("")

        return Data(lines.joined(separator: "\n").utf8)
    }

    static func exportWaypointsGPX(locations: [LCSavedLocation]) -> Data {
        let timestamp = ISO8601DateFormatter().string(from: Date())

        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<gpx version="1.1" creator="LiveContainer" xmlns="http://www.topografix.com/GPX/1/1">"#,
            "  <metadata>",
            "    <name>Saved Locations</name>",
            "    <time>\(timestamp)</time>",
            "  </metadata>"
        ]

        for loc in locations where loc.coordinate.isValid {
            let lat = String(format: "%.6f", loc.latitude)
            let lon = String(format: "%.6f", loc.longitude)
            let escapedName = xmlEscape(loc.name)
            lines.append(#"  <wpt lat="\#(lat)" lon="\#(lon)">"#)
            lines.append("    <name>\(escapedName)</name>")

            let descParts = [loc.subtitle, loc.notes]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !descParts.isEmpty {
                lines.append("    <desc>\(xmlEscape(descParts.joined(separator: " — ")))</desc>")
            }
            lines.append("  </wpt>")
        }

        lines.append("</gpx>")
        lines.append("")

        return Data(lines.joined(separator: "\n").utf8)
    }

    // MARK: - Douglas-Peucker Simplification

    static func simplifyTrack(
        _ points: [LCCoordinatePair],
        maxPoints: Int = defaultMaxTrackPoints
    ) -> [LCCoordinatePair] {
        guard points.count > maxPoints, maxPoints >= 2 else {
            return points
        }

        // Convert to local equirectangular meter coordinates for fast, accurate perpendicular distance.
        let refLatRad = points[0].latitude * .pi / 180.0
        let metersPerDegLat = 111_132.92
        let metersPerDegLon = max(1.0, 111_319.49 * cos(refLatRad))

        let projected: [(x: Double, y: Double)] = points.map {
            (
                x: ($0.longitude - points[0].longitude) * metersPerDegLon,
                y: ($0.latitude - points[0].latitude) * metersPerDegLat
            )
        }

        // Start with a tight tolerance and escalate until the simplified polyline fits within maxPoints.
        var lowEpsilon = 0.0
        var highEpsilon = 1.0
        var bestIndices = douglasPeuckerIndices(projected, epsilon: highEpsilon)

        while bestIndices.count > maxPoints && highEpsilon < 1_000_000.0 {
            lowEpsilon = highEpsilon
            highEpsilon *= 2.0
            bestIndices = douglasPeuckerIndices(projected, epsilon: highEpsilon)
        }

        // Refine tolerance via binary search to preserve maximum detail under the cap.
        if bestIndices.count <= maxPoints {
            for _ in 0..<14 {
                let mid = (lowEpsilon + highEpsilon) * 0.5
                let candidate = douglasPeuckerIndices(projected, epsilon: mid)
                if candidate.count <= maxPoints {
                    bestIndices = candidate
                    highEpsilon = mid
                } else {
                    lowEpsilon = mid
                }
            }
        }

        // Final safeguard if an extremely degenerate track still exceeded the cap.
        if bestIndices.count > maxPoints {
            let strideStep = Double(bestIndices.count - 1) / Double(maxPoints - 1)
            var sampled: [Int] = []
            sampled.reserveCapacity(maxPoints)
            for i in 0..<(maxPoints - 1) {
                sampled.append(bestIndices[Int(Double(i) * strideStep)])
            }
            sampled.append(bestIndices[bestIndices.count - 1])
            bestIndices = sampled
        }

        return bestIndices.map { points[$0] }
    }

    private static func douglasPeuckerIndices(
        _ pts: [(x: Double, y: Double)],
        epsilon: Double
    ) -> [Int] {
        let n = pts.count
        guard n > 2 else { return Array(0..<n) }

        var keep = [Bool](repeating: false, count: n)
        keep[0] = true
        keep[n - 1] = true

        // Iterative stack avoids stack overflow on massive GPX files.
        var stack: [(Int, Int)] = [(0, n - 1)]
        let epsilonSq = epsilon * epsilon

        while let (start, end) = stack.popLast() {
            guard end > start + 1 else { continue }

            var maxDistSq = -1.0
            var maxIndex = start

            let a = pts[start]
            let b = pts[end]
            let dx = b.x - a.x
            let dy = b.y - a.y
            let segLenSq = dx * dx + dy * dy

            for idx in (start + 1)..<end {
                let p = pts[idx]
                let distSq: Double
                if segLenSq <= 1e-12 {
                    let px = p.x - a.x
                    let py = p.y - a.y
                    distSq = px * px + py * py
                } else {
                    let t = max(0.0, min(1.0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / segLenSq))
                    let projX = a.x + t * dx
                    let projY = a.y + t * dy
                    let ex = p.x - projX
                    let ey = p.y - projY
                    distSq = ex * ex + ey * ey
                }

                if distSq > maxDistSq {
                    maxDistSq = distSq
                    maxIndex = idx
                }
            }

            if maxDistSq > epsilonSq {
                keep[maxIndex] = true
                stack.append((start, maxIndex))
                stack.append((maxIndex, end))
            }
        }

        var result: [Int] = []
        result.reserveCapacity(n)
        for i in 0..<n where keep[i] {
            result.append(i)
        }
        return result
    }

    private static func deduplicateConsecutive(_ coords: [LCCoordinatePair]) -> [LCCoordinatePair] {
        var result: [LCCoordinatePair] = []
        result.reserveCapacity(coords.count)
        for coord in coords where coord.isValid {
            if let last = result.last,
               abs(last.latitude - coord.latitude) < 1e-8,
               abs(last.longitude - coord.longitude) < 1e-8 {
                continue
            }
            result.append(coord)
        }
        return result
    }

    private static func xmlEscape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

// MARK: - Private XMLParser Delegate

private nonisolated final class GPXParserDelegate: NSObject, XMLParserDelegate {
    var trackPoints: [LCCoordinatePair] = []
    var routePoints: [LCCoordinatePair] = []
    var waypoints: [LCRouteWaypoint] = []

    private var metadataName: String?
    private var trackName: String?
    private var routeName: String?

    private var elementStack: [String] = []
    private var currentText = ""

    private var pendingWaypointCoordinate: LCCoordinatePair?
    private var pendingWaypointName: String?

    var resolvedName: String? {
        [trackName, routeName, metadataName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        let localName = Self.stripNamespace(elementName).lowercased()
        elementStack.append(localName)
        currentText = ""

        switch localName {
        case "trkpt":
            if let coord = Self.parseCoordinate(from: attributeDict) {
                trackPoints.append(coord)
            }
        case "rtept":
            if let coord = Self.parseCoordinate(from: attributeDict) {
                routePoints.append(coord)
            }
        case "wpt":
            pendingWaypointCoordinate = Self.parseCoordinate(from: attributeDict)
            pendingWaypointName = nil
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if elementStack.last == "name" {
            currentText.append(string)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let localName = Self.stripNamespace(elementName).lowercased()
        let parent = elementStack.count >= 2 ? elementStack[elementStack.count - 2] : nil

        if localName == "name" {
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                switch parent {
                case "wpt":
                    pendingWaypointName = trimmed
                case "trk":
                    if trackName == nil { trackName = trimmed }
                case "rte":
                    if routeName == nil { routeName = trimmed }
                case "metadata", "gpx":
                    if metadataName == nil { metadataName = trimmed }
                default:
                    break
                }
            }
        } else if localName == "wpt" {
            if let coord = pendingWaypointCoordinate {
                let fallback = "Waypoint \(waypoints.count + 1)"
                let name = pendingWaypointName ?? fallback
                waypoints.append(
                    LCRouteWaypoint(name: name, latitude: coord.latitude, longitude: coord.longitude)
                )
            }
            pendingWaypointCoordinate = nil
            pendingWaypointName = nil
        }

        if !elementStack.isEmpty {
            elementStack.removeLast()
        }
        currentText = ""
    }

    private static func stripNamespace(_ name: String) -> String {
        if let colon = name.lastIndex(of: ":") {
            return String(name[name.index(after: colon)...])
        }
        return name
    }

    private static func parseCoordinate(from attributes: [String: String]) -> LCCoordinatePair? {
        let latText = attributes["lat"] ?? attributes["LAT"]
        let lonText = attributes["lon"] ?? attributes["LON"]
        guard let latText, let lonText,
              let lat = Double(latText.trimmingCharacters(in: .whitespacesAndNewlines)),
              let lon = Double(lonText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        let pair = LCCoordinatePair(latitude: lat, longitude: lon)
        return pair.isValid ? pair : nil
    }
}
