//
//  LCSelfSignerDeviceToolsView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Cryptex1 Developer Disk Image (DDI) mounter and on-device GPS Location Simulation tools.
struct LCSelfSignerDeviceToolsView: View {
    private let signerManager = LCSelfSignerManager.shared

    @State private var latitudeText = ""
    @State private var longitudeText = ""
    @State private var customLabel = ""
    @State private var isMountingDDI = false
    @State private var isUpdatingLocation = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    var body: some View {
        let tools = signerManager.deviceToolsStatus
        List {
            if let statusMessage {
                Section {
                    Label(statusMessage, systemImage: "checkmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.green)
                }
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            ddiSection(tools: tools)
            activeLocationSection(tools: tools)
            presetsSection
            customCoordinatesSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Device Tools")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await signerManager.refreshDeviceToolsStatus()
        }
        .refreshable {
            await signerManager.refreshDeviceToolsStatus()
        }
    }

    // MARK: - Cryptex1 Developer Disk Image

    private func ddiSection(tools: LCDeviceToolsStatus) -> some View {
        Section {
            LabeledContent("Mount Status") {
                Text(tools.ddiMounted ? "Mounted" : "Not Mounted")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tools.ddiMounted ? .green : .orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((tools.ddiMounted ? Color.green : Color.orange).opacity(0.14), in: Capsule())
            }

            if let version = tools.ddiVersion, !version.isEmpty {
                LabeledContent("Image Version", value: version)
            }

            LabeledContent("Local Cache") {
                Text(tools.ddiCachedLocally ? "Cached On-Device" : "Not Cached")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Button {
                Task { await mountDDI() }
            } label: {
                HStack(spacing: 8) {
                    if isMountingDDI {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "externaldrive.badge.checkmark")
                    }
                    Text(isMountingDDI ? "Mounting DDI…" : "Download & Mount DDI")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isMountingDDI || signerManager.isBusy)
        } header: {
            Text("Cryptex1 Developer Disk Image")
        } footer: {
            Text("Required for developer services such as Location Simulation and debug tooling over the local loopback tunnel.")
        }
    }

    // MARK: - Active Simulated Location

    @ViewBuilder
    private func activeLocationSection(tools: LCDeviceToolsStatus) -> some View {
        if tools.isSimulatingLocation {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Image(systemName: "location.fill")
                            .font(.title3)
                            .foregroundStyle(.blue)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(tools.simulatedLabel ?? "Custom Simulated Location")
                                .font(.headline)
                            if let lat = tools.simulatedLatitude, let lon = tools.simulatedLongitude {
                                Text(String(format: "%.5f, %.5f", lat, lon))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Button(role: .destructive) {
                        Task { await clearLocation() }
                    } label: {
                        Label("Clear Location", systemImage: "location.slash.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(.bordered)
                    .disabled(isUpdatingLocation)
                }
                .padding(.vertical, 4)
            } header: {
                Text("Active Simulated Location")
            }
        }
    }

    // MARK: - Built-In Presets

    private var presetsSection: some View {
        Section {
            ForEach(LCSimulatedLocationPreset.builtIn) { preset in
                Button {
                    Task {
                        await simulate(
                            latitude: preset.latitude,
                            longitude: preset.longitude,
                            label: "\(preset.name), \(preset.subtitle)"
                        )
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "mappin.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(preset.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(preset.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 8)

                        Text(String(format: "%.2f, %.2f", preset.latitude, preset.longitude))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isUpdatingLocation)
            }
        } header: {
            Text("Location Presets")
        }
    }

    // MARK: - Custom Coordinates

    private var customCoordinatesSection: some View {
        Section {
            TextField("Latitude (-90 to 90)", text: $latitudeText)
                .keyboardType(.numbersAndPunctuation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            TextField("Longitude (-180 to 180)", text: $longitudeText)
                .keyboardType(.numbersAndPunctuation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            TextField("Label (optional)", text: $customLabel)

            Button {
                Task { await simulateCustomCoordinates() }
            } label: {
                HStack(spacing: 8) {
                    if isUpdatingLocation {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "location.north.circle.fill")
                    }
                    Text("Simulate Location")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isUpdatingLocation || latitudeText.isEmpty || longitudeText.isEmpty)
        } header: {
            Text("Custom Coordinates")
        } footer: {
            Text("Simulated GPS coordinates apply system-wide until cleared or the device restarts.")
        }
    }

    // MARK: - Actions

    private func mountDDI() async {
        guard !isMountingDDI else { return }
        isMountingDDI = true
        errorMessage = nil
        statusMessage = nil
        defer { isMountingDDI = false }

        do {
            statusMessage = try await signerManager.mountDDI()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func simulateCustomCoordinates() async {
        let trimmedLat = latitudeText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLon = longitudeText.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let lat = Double(trimmedLat), (-90.0...90.0).contains(lat) else {
            errorMessage = "Enter a valid latitude between -90 and 90."
            return
        }
        guard let lon = Double(trimmedLon), (-180.0...180.0).contains(lon) else {
            errorMessage = "Enter a valid longitude between -180 and 180."
            return
        }

        let trimmedLabel = customLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        await simulate(latitude: lat, longitude: lon, label: trimmedLabel.isEmpty ? nil : trimmedLabel)
    }

    private func simulate(latitude: Double, longitude: Double, label: String?) async {
        guard !isUpdatingLocation else { return }
        isUpdatingLocation = true
        errorMessage = nil
        statusMessage = nil
        defer { isUpdatingLocation = false }

        do {
            try await signerManager.setSimulatedLocation(latitude: latitude, longitude: longitude, label: label)
            statusMessage = "Simulating \(label ?? String(format: "%.4f, %.4f", latitude, longitude))."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func clearLocation() async {
        guard !isUpdatingLocation else { return }
        isUpdatingLocation = true
        errorMessage = nil
        statusMessage = nil
        defer { isUpdatingLocation = false }

        do {
            try await signerManager.clearSimulatedLocation()
            statusMessage = "Simulated location cleared."
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
