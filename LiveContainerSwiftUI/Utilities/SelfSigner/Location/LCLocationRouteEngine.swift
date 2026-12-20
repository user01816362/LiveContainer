//
//  LCLocationRouteEngine.swift
//  LiveContainerSwiftUI
//
//  Road-snapped multi-waypoint route calculation (MKDirections with straight-line fallback),
//  1 Hz ContinuousClock route playback streaming, static-pin natural GPS micro-drift,
//  and background audio keep-alive lifecycle management.
//

import CoreLocation
import Foundation
import MapKit
import Observation

@MainActor
@Observable
final class LCLocationRouteEngine {
    static let shared = LCLocationRouteEngine()

    // MARK: - Observable State

    private(set) var waypoints: [LCRouteWaypoint] = []
    private(set) var routeCoordinates: [LCCoordinatePair] = []
    private(set) var totalDistanceMeters: Double = 0

    var transportMode: LCRouteTransportMode = .walking
    var speedMps: Double = LCRouteTransportMode.walking.defaultSpeedMps {
        didSet {
            let clamped = min(60.0, max(0.2, speedMps))
            if speedMps != clamped {
                speedMps = clamped
            }
        }
    }
    var loopMode: LCRouteLoopMode = .once

    private(set) var isCalculatingRoute: Bool = false
    private(set) var isPlaying: Bool = false
    private(set) var isPaused: Bool = false
    private(set) var isStaticDriftActive: Bool = false

    private(set) var progressFraction: Double = 0
    private(set) var traveledMeters: Double = 0
    private(set) var currentCoordinate: LCCoordinatePair?
    private(set) var currentBearing: Double = 0
    private(set) var statusMessage: String?
    private(set) var errorMessage: String?

    var hasRoute: Bool {
        routeCoordinates.count >= 2 && totalDistanceMeters > 0
    }

    var remainingDistanceMeters: Double {
        max(0, totalDistanceMeters - traveledMeters)
    }

    var estimatedRemainingSeconds: TimeInterval {
        speedMps > 0 ? remainingDistanceMeters / speedMps : 0
    }

    var estimatedTotalSeconds: TimeInterval {
        speedMps > 0 ? totalDistanceMeters / speedMps : 0
    }

    // MARK: - Internal State

    @ObservationIgnored private var cumulativeDistances: [Double] = []
    @ObservationIgnored private var hasCustomPolyline: Bool = false
    @ObservationIgnored private var routeCalculationGeneration: UInt64 = 0

    @ObservationIgnored private var playbackTask: Task<Void, Never>?
    @ObservationIgnored private var staticDriftTask: Task<Void, Never>?
    @ObservationIgnored private var activeRPPairingData: Data?
    @ObservationIgnored private var activeCachedPort: UInt16?
    @ObservationIgnored private var staticDriftBaseCoordinate: LCCoordinatePair?
    @ObservationIgnored private var staticDriftRPPairingData: Data?
    @ObservationIgnored private var staticDriftCachedPort: UInt16?
    @ObservationIgnored private var isReversingDirection: Bool = false

    @ObservationIgnored private var driftOffsetNorthMeters: Double = 0
    @ObservationIgnored private var driftOffsetEastMeters: Double = 0
    @ObservationIgnored private var audioKeepAlive: LCSelfSignerAudioKeepAlive?

    private init() {}

    // MARK: - Waypoint & Route Management

    func addWaypoint(_ coord: CLLocationCoordinate2D, name: String? = nil) async {
        let pair = LCCoordinatePair(coord)
        guard pair.isValid else { return }

        stopPlaybackOnly()
        hasCustomPolyline = false

        let resolvedName: String
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            resolvedName = "Stop \(waypoints.count + 1)"
        }

        waypoints.append(LCRouteWaypoint(name: resolvedName, coordinate: coord))
        await recalculateRoute()
    }

    func removeLastWaypoint() async {
        guard !waypoints.isEmpty else { return }
        stopPlaybackOnly()
        hasCustomPolyline = false
        waypoints.removeLast()
        await recalculateRoute()
    }

    func removeWaypoint(id: UUID) async {
        guard let index = waypoints.firstIndex(where: { $0.id == id }) else { return }
        stopPlaybackOnly()
        hasCustomPolyline = false
        waypoints.remove(at: index)
        await recalculateRoute()
    }

    func reverseWaypoints() async {
        guard waypoints.count >= 2 else { return }
        stopPlaybackOnly()
        waypoints.reverse()

        if hasCustomPolyline && routeCoordinates.count >= 2 {
            applyPolyline(routeCoordinates.reversed())
        } else {
            await recalculateRoute()
        }
    }

    func setTransportMode(
        _ mode: LCRouteTransportMode,
        resetSpeedToDefault: Bool = true
    ) async {
        transportMode = mode
        if resetSpeedToDefault {
            speedMps = mode.defaultSpeedMps
        }
        guard waypoints.count >= 2, !hasCustomPolyline else { return }
        stopPlaybackOnly()
        await recalculateRoute()
    }

    func clearRoute() {
        stopPlaybackOnly()
        routeCalculationGeneration &+= 1
        isCalculatingRoute = false
        hasCustomPolyline = false
        waypoints = []
        routeCoordinates = []
        cumulativeDistances = []
        totalDistanceMeters = 0
        traveledMeters = 0
        progressFraction = 0
        currentCoordinate = nil
        currentBearing = 0
        isReversingDirection = false
        statusMessage = nil
        errorMessage = nil
    }

    func loadSavedRoute(_ route: LCSavedRoute) {
        stopPlaybackOnly()
        routeCalculationGeneration &+= 1
        isCalculatingRoute = false
        errorMessage = nil

        waypoints = route.waypoints
        transportMode = route.transportMode
        speedMps = route.speedMps
        loopMode = route.loopMode
        hasCustomPolyline = true

        let validCoords = route.coordinates.filter(\.isValid)
        if validCoords.count >= 2 {
            applyPolyline(validCoords)
        } else if waypoints.count >= 2 {
            applyPolyline(waypoints.map(\.coordinate))
        } else {
            applyPolyline([])
        }
    }

    func loadGPXCoordinates(_ coords: [LCCoordinatePair], name: String) {
        stopPlaybackOnly()
        routeCalculationGeneration &+= 1
        isCalculatingRoute = false
        errorMessage = nil

        let valid = coords.filter(\.isValid)
        guard !valid.isEmpty else {
            clearRoute()
            return
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = trimmedName.isEmpty ? "GPX Route" : trimmedName

        if valid.count == 1 {
            waypoints = [LCRouteWaypoint(name: label, latitude: valid[0].latitude, longitude: valid[0].longitude)]
            hasCustomPolyline = true
            applyPolyline(valid)
            return
        }

        let first = valid[0]
        let last = valid[valid.count - 1]
        waypoints = [
            LCRouteWaypoint(name: "\(label) Start", latitude: first.latitude, longitude: first.longitude),
            LCRouteWaypoint(name: "\(label) End", latitude: last.latitude, longitude: last.longitude)
        ]
        hasCustomPolyline = true
        applyPolyline(valid)
        statusMessage = "Loaded \(valid.count) GPX points."
    }

    func makeSavedRoute(name: String) -> LCSavedRoute? {
        guard routeCoordinates.count >= 2 else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "Saved Route" : trimmed
        return LCSavedRoute(
            name: finalName,
            waypoints: waypoints,
            coordinates: routeCoordinates,
            transportMode: transportMode,
            speedMps: speedMps,
            loopMode: loopMode,
            totalDistanceMeters: totalDistanceMeters
        )
    }

    func seek(toFraction fraction: Double) {
        guard hasRoute else { return }
        let clamped = min(1.0, max(0.0, fraction))
        traveledMeters = clamped * totalDistanceMeters
        progressFraction = clamped
        let sample = sampleRoute(atDistance: traveledMeters, reversed: isReversingDirection)
        currentCoordinate = sample.coordinate
        currentBearing = sample.bearing
    }

    // MARK: - Playback Controls

    func startPlayback(
        rpPairingData: Data,
        cachedPort: UInt16?,
        statusProvider: () -> LCDeviceToolsStatus
    ) async throws {
        guard hasRoute else {
            throw LCSelfSignerError.locationFailed(
                "Add at least two waypoints to build a route before starting simulation."
            )
        }
        guard !rpPairingData.isEmpty else {
            throw LCSelfSignerError.missingPairingFile
        }

        stopStaticDrift()
        playbackTask?.cancel()
        playbackTask = nil

        errorMessage = nil
        if progressFraction >= 1.0 && loopMode == .once {
            traveledMeters = 0
            progressFraction = 0
            isReversingDirection = false
        }

        let initialSample = sampleRoute(atDistance: traveledMeters, reversed: isReversingDirection)
        currentCoordinate = initialSample.coordinate
        currentBearing = initialSample.bearing

        let toolsStatus = statusProvider()
        statusMessage = toolsStatus.ddiMounted
            ? "Starting route simulation…"
            : "Mounting Developer Disk Image…"

        let initialLabel = waypoints.first?.name ?? "Route Simulation"
        let initialResult = try await LCSelfSignerDeviceToolsService.shared.setLocation(
            latitude: initialSample.coordinate.latitude,
            longitude: initialSample.coordinate.longitude,
            label: initialLabel,
            rpPairingData: rpPairingData,
            cachedPort: cachedPort
        ) { [weak self] message in
            Task { @MainActor [weak self] in
                self?.statusMessage = message
            }
        }

        activeRPPairingData = rpPairingData
        activeCachedPort = initialResult.resolvedPort > 0 ? initialResult.resolvedPort : cachedPort
        isPlaying = true
        isPaused = false
        statusMessage = "Simulating route…"
        resetDriftOffsets()
        updateKeepAliveState()

        launchPlaybackLoop()
    }

    func pause() {
        guard isPlaying else { return }
        playbackTask?.cancel()
        playbackTask = nil
        isPlaying = false
        isPaused = true
        statusMessage = "Route paused."
        updateKeepAliveState()
    }

    func resume() {
        guard isPaused, hasRoute, activeRPPairingData != nil else { return }
        stopStaticDrift()
        errorMessage = nil
        isPlaying = true
        isPaused = false
        statusMessage = "Simulating route…"
        updateKeepAliveState()
        launchPlaybackLoop()
    }

    func stop(clearDeviceLocation: Bool = false) {
        playbackTask?.cancel()
        playbackTask = nil
        staticDriftTask?.cancel()
        staticDriftTask = nil

        isPlaying = false
        isPaused = false
        isStaticDriftActive = false
        traveledMeters = 0
        progressFraction = 0
        isReversingDirection = false
        activeRPPairingData = nil
        activeCachedPort = nil
        statusMessage = nil
        resetDriftOffsets()

        if let first = routeCoordinates.first {
            currentCoordinate = first
            if routeCoordinates.count >= 2 {
                currentBearing = first.bearing(to: routeCoordinates[1])
            }
        }

        updateKeepAliveState()

        if clearDeviceLocation {
            Task {
                _ = try? await LCSelfSignerDeviceToolsService.shared.clearLocation()
            }
        }
    }

    // MARK: - Static-Pin Natural GPS Micro-Drift

    func startStaticDrift(
        around coordinate: LCCoordinatePair,
        rpPairingData: Data,
        cachedPort: UInt16?
    ) {
        guard coordinate.isValid, !rpPairingData.isEmpty else { return }
        guard !isPlaying else { return }

        staticDriftTask?.cancel()
        staticDriftTask = nil

        staticDriftBaseCoordinate = coordinate
        staticDriftRPPairingData = rpPairingData
        staticDriftCachedPort = cachedPort
        isStaticDriftActive = true
        resetDriftOffsets()
        updateKeepAliveState()

        staticDriftTask = Task { [weak self] in
            let clock = ContinuousClock()
            while !Task.isCancelled {
                try? await clock.sleep(for: .milliseconds(1_500))
                guard !Task.isCancelled, let self else { break }

                let settings = LCLocationStore.shared.settings
                guard settings.naturalGPSDriftEnabled else {
                    self.stopStaticDrift()
                    break
                }

                let drifted = self.applyNaturalDrift(
                    to: coordinate,
                    radiusMeters: settings.driftRadiusMeters
                )
                do {
                    try await LCSelfSignerDeviceToolsService.shared.streamLocation(
                        latitude: drifted.latitude,
                        longitude: drifted.longitude,
                        rpPairingData: rpPairingData,
                        cachedPort: cachedPort
                    )
                } catch is CancellationError {
                    break
                } catch {
                    self.errorMessage = error.localizedDescription
                    self.stopStaticDrift()
                    break
                }
            }
        }
    }

    func stopStaticDrift() {
        staticDriftTask?.cancel()
        staticDriftTask = nil
        staticDriftBaseCoordinate = nil
        staticDriftRPPairingData = nil
        staticDriftCachedPort = nil
        guard isStaticDriftActive else { return }
        isStaticDriftActive = false
        resetDriftOffsets()
        updateKeepAliveState()
    }

    /// Applies live changes to `naturalGPSDriftEnabled` and `backgroundKeepAliveForRoutes`
    /// without restarting an active route or static pin simulation.
    func syncSettingsChange() {
        let settings = LCLocationStore.shared.settings

        if !settings.naturalGPSDriftEnabled {
            let baseCoord = staticDriftBaseCoordinate
            let rpData = staticDriftRPPairingData
            let port = staticDriftCachedPort
            resetDriftOffsets()
            if isStaticDriftActive {
                stopStaticDrift()
                if let baseCoord, baseCoord.isValid, let rpData, !rpData.isEmpty {
                    Task {
                        try? await LCSelfSignerDeviceToolsService.shared.streamLocation(
                            latitude: baseCoord.latitude,
                            longitude: baseCoord.longitude,
                            rpPairingData: rpData,
                            cachedPort: port
                        )
                    }
                }
            }
        } else if !isPlaying && !isPaused && !isStaticDriftActive {
            let tools = LCSelfSignerManager.shared.deviceToolsStatus
            if tools.isSimulatingLocation,
               let lat = tools.simulatedLatitude,
               let lon = tools.simulatedLongitude,
               let rpData = LCSelfSignerKeychain.loadRPPairingData(),
               !rpData.isEmpty {
                let coord = LCCoordinatePair(latitude: lat, longitude: lon)
                if coord.isValid {
                    startStaticDrift(
                        around: coord,
                        rpPairingData: rpData,
                        cachedPort: LCSelfSignerManager.shared.pairingStatus.cachedRPPairingPort
                    )
                }
            }
        }

        updateKeepAliveState()
    }

    // MARK: - Private Route Calculation

    private func recalculateRoute() async {
        routeCalculationGeneration &+= 1
        let generation = routeCalculationGeneration
        errorMessage = nil

        guard waypoints.count >= 2 else {
            isCalculatingRoute = false
            if let sole = waypoints.first {
                applyPolyline([sole.coordinate])
            } else {
                applyPolyline([])
            }
            return
        }

        isCalculatingRoute = true
        statusMessage = "Calculating route…"

        let snapshotWaypoints = waypoints
        let mode = transportMode

        var stitched: [LCCoordinatePair] = []
        var usedFallback = false

        for index in 0..<(snapshotWaypoints.count - 1) {
            guard generation == routeCalculationGeneration else { return }

            let start = snapshotWaypoints[index].coordinate
            let end = snapshotWaypoints[index + 1].coordinate

            let segment: [LCCoordinatePair]
            if let snapped = await calculateDirectionsSegment(from: start, to: end, mode: mode),
               snapped.count >= 2 {
                segment = snapped
            } else {
                usedFallback = true
                segment = interpolateStraightLine(from: start, to: end)
            }

            if stitched.isEmpty {
                stitched.append(contentsOf: segment)
            } else if let first = segment.first, let last = stitched.last,
                      first.distance(to: last) < 0.5 {
                stitched.append(contentsOf: segment.dropFirst())
            } else {
                stitched.append(contentsOf: segment)
            }
        }

        guard generation == routeCalculationGeneration else { return }
        isCalculatingRoute = false
        applyPolyline(stitched)
        statusMessage = usedFallback
            ? "Route ready (straight-line fallback on offline segment)."
            : nil
    }

    private func calculateDirectionsSegment(
        from start: LCCoordinatePair,
        to end: LCCoordinatePair,
        mode: LCRouteTransportMode
    ) async -> [LCCoordinatePair]? {
        let request = MKDirections.Request()
        request.source = MKMapItem(
            location: CLLocation(latitude: start.latitude, longitude: start.longitude),
            address: nil
        )
        request.destination = MKMapItem(
            location: CLLocation(latitude: end.latitude, longitude: end.longitude),
            address: nil
        )
        request.transportType = mode.mkTransportType
        request.requestsAlternateRoutes = false

        do {
            let response = try await MKDirections(request: request).calculate()
            guard let polyline = response.routes.first?.polyline else {
                return nil
            }
            let count = polyline.pointCount
            guard count >= 2 else { return nil }

            var rawCoords = [CLLocationCoordinate2D](
                repeating: kCLLocationCoordinate2DInvalid,
                count: count
            )
            polyline.getCoordinates(&rawCoords, range: NSRange(location: 0, length: count))

            let pairs = rawCoords.map(LCCoordinatePair.init).filter(\.isValid)
            return pairs.count >= 2 ? pairs : nil
        } catch {
            return nil
        }
    }

    private func interpolateStraightLine(
        from start: LCCoordinatePair,
        to end: LCCoordinatePair
    ) -> [LCCoordinatePair] {
        let distance = start.distance(to: end)
        guard distance > 1.0 else { return [start, end] }

        // Produce intermediate vertices roughly every 25 meters, capped at 200 segments.
        let steps = min(200, max(2, Int(ceil(distance / 25.0))))
        var points: [LCCoordinatePair] = []
        points.reserveCapacity(steps + 1)
        for i in 0...steps {
            let t = Double(i) / Double(steps)
            let lat = start.latitude + (end.latitude - start.latitude) * t
            let lon = start.longitude + (end.longitude - start.longitude) * t
            points.append(LCCoordinatePair(latitude: lat, longitude: lon))
        }
        return points
    }

    private func applyPolyline(_ coords: [LCCoordinatePair]) {
        routeCoordinates = coords
        cumulativeDistances = []
        traveledMeters = 0
        progressFraction = 0
        isReversingDirection = false

        guard !coords.isEmpty else {
            totalDistanceMeters = 0
            currentCoordinate = nil
            currentBearing = 0
            return
        }

        cumulativeDistances.reserveCapacity(coords.count)
        cumulativeDistances.append(0)

        var running = 0.0
        for i in 1..<coords.count {
            running += coords[i - 1].distance(to: coords[i])
            cumulativeDistances.append(running)
        }

        totalDistanceMeters = running
        currentCoordinate = coords[0]
        if coords.count >= 2 {
            currentBearing = coords[0].bearing(to: coords[1])
        } else {
            currentBearing = 0
        }
    }

    // MARK: - Private Playback Loop

    private func launchPlaybackLoop() {
        playbackTask?.cancel()

        guard let rpData = activeRPPairingData else {
            isPlaying = false
            updateKeepAliveState()
            return
        }
        let port = activeCachedPort

        playbackTask = Task { [weak self] in
            let clock = ContinuousClock()
            var lastTick = clock.now

            while !Task.isCancelled {
                let nextTick = lastTick.advanced(by: .seconds(1))
                try? await clock.sleep(until: nextTick)
                guard !Task.isCancelled, let self, self.isPlaying else { break }

                let now = clock.now
                let elapsed = lastTick.duration(to: now)
                lastTick = now

                let elapsedSeconds = max(
                    0.1,
                    Double(elapsed.components.seconds)
                        + Double(elapsed.components.attoseconds) / 1e18
                )

                let stepMeters = self.speedMps * elapsedSeconds
                let reachedEndOnce = self.advanceDistance(by: stepMeters)

                let sample = self.sampleRoute(
                    atDistance: self.traveledMeters,
                    reversed: self.isReversingDirection
                )
                self.currentCoordinate = sample.coordinate
                self.currentBearing = sample.bearing
                self.progressFraction = self.totalDistanceMeters > 0
                    ? min(1.0, max(0.0, self.traveledMeters / self.totalDistanceMeters))
                    : 1.0

                let settings = LCLocationStore.shared.settings
                let coordinateToSend = settings.naturalGPSDriftEnabled
                    ? self.applyNaturalDrift(to: sample.coordinate, radiusMeters: settings.driftRadiusMeters)
                    : sample.coordinate

                do {
                    try await LCSelfSignerDeviceToolsService.shared.streamLocation(
                        latitude: coordinateToSend.latitude,
                        longitude: coordinateToSend.longitude,
                        rpPairingData: rpData,
                        cachedPort: port
                    )
                } catch is CancellationError {
                    break
                } catch {
                    self.errorMessage = error.localizedDescription
                    self.isPlaying = false
                    self.isPaused = true
                    self.statusMessage = "Route paused due to connection error."
                    self.updateKeepAliveState()
                    break
                }

                if reachedEndOnce {
                    self.isPlaying = false
                    self.isPaused = false
                    self.progressFraction = 1.0
                    self.statusMessage = "Route complete."
                    self.updateKeepAliveState()
                    break
                }
            }
        }
    }

    /// Advances `traveledMeters` according to `loopMode`.
    /// Returns `true` if a `.once` route reached its destination and should finish.
    private func advanceDistance(by stepMeters: Double) -> Bool {
        guard totalDistanceMeters > 0 else { return true }

        switch loopMode {
        case .once:
            traveledMeters += stepMeters
            if traveledMeters >= totalDistanceMeters {
                traveledMeters = totalDistanceMeters
                return true
            }
            return false

        case .loop:
            traveledMeters = (traveledMeters + stepMeters)
                .truncatingRemainder(dividingBy: totalDistanceMeters)
            if traveledMeters < 0 {
                traveledMeters += totalDistanceMeters
            }
            return false

        case .roundTrip:
            var remaining = stepMeters
            while remaining > 0 {
                if !isReversingDirection {
                    let toEnd = totalDistanceMeters - traveledMeters
                    if remaining >= toEnd {
                        remaining -= toEnd
                        traveledMeters = totalDistanceMeters
                        isReversingDirection = true
                    } else {
                        traveledMeters += remaining
                        remaining = 0
                    }
                } else {
                    if remaining >= traveledMeters {
                        remaining -= traveledMeters
                        traveledMeters = 0
                        isReversingDirection = false
                    } else {
                        traveledMeters -= remaining
                        remaining = 0
                    }
                }
            }
            return false
        }
    }

    private func sampleRoute(
        atDistance distance: Double,
        reversed: Bool
    ) -> (coordinate: LCCoordinatePair, bearing: Double) {
        guard routeCoordinates.count >= 2,
              cumulativeDistances.count == routeCoordinates.count else {
            return (routeCoordinates.first ?? LCCoordinatePair(latitude: 0, longitude: 0), 0)
        }

        let clamped = min(totalDistanceMeters, max(0.0, distance))

        // Binary search for segment containing `clamped`.
        var low = 0
        var high = cumulativeDistances.count - 1
        while low + 1 < high {
            let mid = (low + high) / 2
            if cumulativeDistances[mid] <= clamped {
                low = mid
            } else {
                high = mid
            }
        }

        let startDist = cumulativeDistances[low]
        let endDist = cumulativeDistances[high]
        let segLen = endDist - startDist
        let a = routeCoordinates[low]
        let b = routeCoordinates[high]

        let coord: LCCoordinatePair
        if segLen <= 1e-6 {
            coord = a
        } else {
            let t = min(1.0, max(0.0, (clamped - startDist) / segLen))
            coord = LCCoordinatePair(
                latitude: a.latitude + (b.latitude - a.latitude) * t,
                longitude: a.longitude + (b.longitude - a.longitude) * t
            )
        }

        let bearing = reversed ? b.bearing(to: a) : a.bearing(to: b)
        return (coord, bearing)
    }

    // MARK: - Drift & Keep-Alive Helpers

    private func resetDriftOffsets() {
        driftOffsetNorthMeters = 0
        driftOffsetEastMeters = 0
    }

    private func applyNaturalDrift(
        to base: LCCoordinatePair,
        radiusMeters: Double
    ) -> LCCoordinatePair {
        let clampedRadius = min(15.0, max(0.2, radiusMeters))
        let step = clampedRadius * 0.35

        // Gentle spring-damped random walk keeps drift organic and bounded within radiusMeters.
        driftOffsetNorthMeters = driftOffsetNorthMeters * 0.72 + Double.random(in: -step...step)
        driftOffsetEastMeters = driftOffsetEastMeters * 0.72 + Double.random(in: -step...step)

        let magnitude = hypot(driftOffsetNorthMeters, driftOffsetEastMeters)
        if magnitude > clampedRadius, magnitude > 0 {
            let scale = clampedRadius / magnitude
            driftOffsetNorthMeters *= scale
            driftOffsetEastMeters *= scale
        }

        let finalDist = hypot(driftOffsetNorthMeters, driftOffsetEastMeters)
        guard finalDist > 1e-4 else { return base }

        let bearingRad = atan2(driftOffsetEastMeters, driftOffsetNorthMeters)
        let bearingDeg = (bearingRad * 180.0 / .pi + 360.0).truncatingRemainder(dividingBy: 360.0)
        return base.offset(distanceMeters: finalDist, bearingDegrees: bearingDeg)
    }

    private func stopPlaybackOnly() {
        playbackTask?.cancel()
        playbackTask = nil
        isPlaying = false
        isPaused = false
        updateKeepAliveState()
    }

    private func updateKeepAliveState() {
        let shouldKeepAlive = (isPlaying || isStaticDriftActive)
            && LCLocationStore.shared.settings.backgroundKeepAliveForRoutes

        if shouldKeepAlive {
            let keepAlive = audioKeepAlive ?? LCSelfSignerAudioKeepAlive()
            audioKeepAlive = keepAlive
            keepAlive.start()
        } else {
            audioKeepAlive?.stop()
        }
    }
}
