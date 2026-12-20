//
//  LCLocationSearchChrome.swift
//  LiveContainerSwiftUI
//
//  Top floating search capsule, autocomplete dropdown, mode/status pills, and
//  right-edge map controls stack for `LCLocationSimulationView`.
//

import CoreLocation
import MapKit
import SwiftUI

extension LCLocationSimulationView {
    // MARK: - Top Floating Chrome (Search + Autocomplete + Mode/Status Row)

    var topFloatingChrome: some View {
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

    var rightMapControlsStack: some View {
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
}
