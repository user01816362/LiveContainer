//
//  LCLocationModeCards.swift
//  LiveContainerSwiftUI
//
//  Bottom floating Liquid Glass Pin and Route action cards and inline feedback
//  section for `LCLocationSimulationView`.
//

import CoreLocation
import SwiftUI

extension LCLocationSimulationView {
    // MARK: - Bottom Floating Liquid Glass Action Card

    var bottomActionCard: some View {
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
