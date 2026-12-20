//
//  LCLocationMapMarkers.swift
//  LiveContainerSwiftUI
//
//  Full-screen interactive MapKit layer and custom map marker / status dot
//  subviews for `LCLocationSimulationView`.
//

import CoreLocation
import MapKit
import SwiftUI

extension LCLocationSimulationView {
    // MARK: - Full-Screen Map Layer

    var interactiveMapLayer: some View {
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
}

// MARK: - Map Markers & Status Dot Subviews

struct ActiveSimulatedLocationMarker: View {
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

struct SelectedTargetPinMarker: View {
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

struct PulsingStatusDot: View {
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
