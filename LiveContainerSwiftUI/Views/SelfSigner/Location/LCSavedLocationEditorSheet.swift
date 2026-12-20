//
//  LCSavedLocationEditorSheet.swift
//  LiveContainerSwiftUI
//
//  Sheets for creating/editing saved places and entering manual coordinates.
//

import SwiftUI
import UIKit

// MARK: - Saved Location Editor Sheet

struct LCSavedLocationEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let existingLocation: LCSavedLocation?
    private let onSave: (LCSavedLocation) -> Void

    @State private var name: String
    @State private var subtitle: String
    @State private var coordinateInput: String
    @State private var symbolName: String
    @State private var tagColor: LCLocationTagColor
    @State private var isFavorite: Bool
    @State private var notes: String

    private static let symbolChoices: [String] = [
        "mappin.circle.fill",
        "house.fill",
        "briefcase.fill",
        "building.2.fill",
        "star.fill",
        "heart.fill",
        "airplane",
        "tram.fill",
        "car.fill",
        "figure.walk",
        "fork.knife",
        "cup.and.saucer.fill",
        "cart.fill",
        "tree.fill",
        "mountain.2.fill",
        "beach.umbrella.fill",
        "flag.fill",
        "gamecontroller.fill"
    ]

    init(
        existingLocation: LCSavedLocation? = nil,
        initialCoordinate: LCCoordinatePair? = nil,
        initialName: String = "",
        initialSubtitle: String = "",
        defaultFavorite: Bool = true,
        onSave: @escaping (LCSavedLocation) -> Void
    ) {
        self.existingLocation = existingLocation
        self.onSave = onSave

        let initialCoord = existingLocation?.coordinate ?? initialCoordinate
        let formattedCoord = initialCoord.map {
            LCCoordinateFormat.format(
                latitude: $0.latitude,
                longitude: $0.longitude,
                style: LCLocationStore.shared.settings.coordinateFormat
            )
        } ?? ""

        self.name = existingLocation?.name ?? initialName
        self.subtitle = existingLocation?.subtitle ?? initialSubtitle
        self.coordinateInput = formattedCoord
        self.symbolName = existingLocation?.symbolName ?? "mappin.circle.fill"
        self.tagColor = existingLocation?.tagColor ?? .blue
        self.isFavorite = existingLocation?.isFavorite ?? defaultFavorite
        self.notes = existingLocation?.notes ?? ""
    }

    private var parsedCoordinate: LCCoordinatePair? {
        LCCoordinateFormat.parseCoordinates(from: coordinateInput)
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && parsedCoordinate != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                detailsSection
                coordinatesSection
                appearanceSection
                notesSection
                saveButtonSection
            }
            .tint(.blue)
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle(existingLocation == nil ? "Save Place" : "Edit Place")
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    // MARK: - Form Sections

    private var detailsSection: some View {
        Section("Place Details") {
            TextField("Name", text: $name)
                .textInputAutocapitalization(.words)

            TextField("Subtitle or Address (Optional)", text: $subtitle)
                .textInputAutocapitalization(.words)

            Toggle(isOn: $isFavorite) {
                Label("Favorite", systemImage: isFavorite ? "star.fill" : "star")
                    .foregroundStyle(isFavorite ? .yellow : .primary)
            }
        }
    }

    private var coordinatesSection: some View {
        Section {
            HStack(spacing: 8) {
                TextField("37.33460, -122.00900 or DMS", text: $coordinateInput)
                    .font(.subheadline.monospaced())
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Button {
                    if let pasted = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !pasted.isEmpty {
                        coordinateInput = pasted
                    }
                } label: {
                    Image(systemName: "doc.on.clipboard")
                        .font(.subheadline)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Paste coordinates from clipboard")
            }

            if let parsed = parsedCoordinate {
                VStack(alignment: .leading, spacing: 3) {
                    Label("Valid Coordinates", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                    Text(LCCoordinateFormat.format(latitude: parsed.latitude, longitude: parsed.longitude, style: .decimalDegrees))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    Text(LCCoordinateFormat.format(latitude: parsed.latitude, longitude: parsed.longitude, style: .dms))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            } else if !coordinateInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Label("Enter decimal degrees, DMS, or a Maps URL.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Coordinates")
        } footer: {
            Text("Accepts Decimal Degrees, DMS, or pasted Apple/Google Maps links.")
        }
    }

    private var appearanceSection: some View {
        Section("Icon & Color") {
            VStack(alignment: .leading, spacing: 14) {
                // Tag Color Dots
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(LCLocationTagColor.allCases) { colorOption in
                            let isSelected = tagColor == colorOption
                            Button {
                                tagColor = colorOption
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(colorOption.color)
                                        .frame(width: 30, height: 30)
                                    if isSelected {
                                        Circle()
                                            .strokeBorder(colorOption.color, lineWidth: 2.5)
                                            .frame(width: 38, height: 38)
                                        Image(systemName: "checkmark")
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(.white)
                                    }
                                }
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(colorOption.displayName)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 2)
                }
                .scrollIndicators(.hidden)

                Divider()

                // SF Symbol Grid
                let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 6)
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(Self.symbolChoices, id: \.self) { symbol in
                        let isSelected = symbolName == symbol
                        Button {
                            symbolName = symbol
                        } label: {
                            Image(systemName: symbol)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(isSelected ? .white : tagColor.color)
                                .frame(width: 44, height: 44)
                                .background(
                                    isSelected ? tagColor.color : tagColor.color.opacity(0.14),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(symbol)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var notesSection: some View {
        Section("Notes") {
            TextField("Optional notes…", text: $notes, axis: .vertical)
                .lineLimit(2...5)
        }
    }

    private var saveButtonSection: some View {
        Section {
            GlassEffectContainer {
                Button {
                    saveLocation()
                } label: {
                    LCGlassButtonLabel(
                        title: existingLocation == nil ? "Save Place" : "Save Changes",
                        systemImage: "checkmark",
                        prominent: true,
                        fillsWidth: true
                    )
                }
                .buttonStyle(.glassProminent)
                .tint(.blue)
                .controlSize(.large)
                .disabled(!canSave)
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)
        }
    }

    private func saveLocation() {
        guard let coord = parsedCoordinate else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }

        let now = Date()
        let saved = LCSavedLocation(
            id: existingLocation?.id ?? UUID(),
            name: trimmedName,
            subtitle: subtitle.trimmingCharacters(in: .whitespacesAndNewlines),
            latitude: coord.latitude,
            longitude: coord.longitude,
            symbolName: symbolName,
            tagColor: tagColor,
            isFavorite: isFavorite,
            notes: notes.trimmingCharacters(in: .whitespacesAndNewlines),
            createdAt: existingLocation?.createdAt ?? now,
            updatedAt: now
        )
        onSave(saved)
        dismiss()
    }
}

// MARK: - Manual Coordinate Entry Sheet

struct LCManualCoordinateSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let onSelect: (LCCoordinatePair, Bool) -> Void

    @State private var quickInput: String
    @State private var latitudeText: String
    @State private var longitudeText: String

    init(
        initialCoordinate: LCCoordinatePair? = nil,
        onSelect: @escaping (LCCoordinatePair, Bool) -> Void
    ) {
        self.onSelect = onSelect
        if let initialCoordinate, initialCoordinate.isValid {
            self.quickInput = ""
            self.latitudeText = String(format: "%.6f", initialCoordinate.latitude)
            self.longitudeText = String(format: "%.6f", initialCoordinate.longitude)
        } else {
            self.quickInput = ""
            self.latitudeText = ""
            self.longitudeText = ""
        }
    }

    private var resolvedCoordinate: LCCoordinatePair? {
        let trimmedQuick = quickInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuick.isEmpty {
            return LCCoordinateFormat.parseCoordinates(from: trimmedQuick)
        }
        let trimmedLat = latitudeText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLon = longitudeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lat = Double(trimmedLat), let lon = Double(trimmedLon) else {
            return nil
        }
        let pair = LCCoordinatePair(latitude: lat, longitude: lon)
        return pair.isValid ? pair : nil
    }

    private var hasInputError: Bool {
        let hasQuick = !quickInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasLatLon = !latitudeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !longitudeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return (hasQuick || hasLatLon) && resolvedCoordinate == nil
    }

    var body: some View {
        NavigationStack {
            Form {
                quickPasteSection
                latLonSection
                previewSection
                actionSection
            }
            .tint(.blue)
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle("Manual Coordinates")
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private var quickPasteSection: some View {
        Section {
            HStack(spacing: 8) {
                TextField("Paste lat, lon, DMS, or Maps URL", text: $quickInput)
                    .font(.subheadline.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: quickInput) { _, newValue in
                        if let parsed = LCCoordinateFormat.parseCoordinates(from: newValue) {
                            latitudeText = String(format: "%.6f", parsed.latitude)
                            longitudeText = String(format: "%.6f", parsed.longitude)
                        }
                    }

                Button {
                    if let pasted = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !pasted.isEmpty {
                        quickInput = pasted
                    }
                } label: {
                    Image(systemName: "doc.on.clipboard")
                        .font(.subheadline)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Paste from clipboard")
            }
        } header: {
            Text("Quick Parse")
        } footer: {
            Text("Supports decimal pairs (37.3346, -122.0090), DMS (37°20'04.6\"N 122°00'32.4\"W), and Apple or Google Maps links.")
        }
    }

    private var latLonSection: some View {
        Section("Latitude & Longitude") {
            LabeledContent("Latitude") {
                TextField("-90 to 90", text: $latitudeText)
                    .font(.subheadline.monospaced())
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: latitudeText) { _, _ in
                        if !quickInput.isEmpty { quickInput = "" }
                    }
            }

            LabeledContent("Longitude") {
                TextField("-180 to 180", text: $longitudeText)
                    .font(.subheadline.monospaced())
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: longitudeText) { _, _ in
                        if !quickInput.isEmpty { quickInput = "" }
                    }
            }
        }
    }

    @ViewBuilder
    private var previewSection: some View {
        if let coord = resolvedCoordinate {
            Section("Parsed Coordinate") {
                LabeledContent("Decimal") {
                    Text(LCCoordinateFormat.format(latitude: coord.latitude, longitude: coord.longitude, style: .decimalDegrees))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                LabeledContent("DMS") {
                    Text(LCCoordinateFormat.format(latitude: coord.latitude, longitude: coord.longitude, style: .dms))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        } else if hasInputError {
            Section {
                Label("Coordinates are invalid or out of range (-90…90, -180…180).", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    private var actionSection: some View {
        Section {
            GlassEffectContainer(spacing: 10) {
                VStack(spacing: 10) {
                    Button {
                        guard let coord = resolvedCoordinate else { return }
                        onSelect(coord, false)
                        dismiss()
                    } label: {
                        LCGlassButtonLabel(
                            title: "Jump to Map Pin",
                            systemImage: "mappin.and.ellipse",
                            prominent: true,
                            fillsWidth: true
                        )
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.blue)
                    .controlSize(.large)
                    .disabled(resolvedCoordinate == nil)

                    Button {
                        guard let coord = resolvedCoordinate else { return }
                        onSelect(coord, true)
                        dismiss()
                    } label: {
                        LCGlassButtonLabel(
                            title: "Jump & Simulate Now",
                            systemImage: "location.north.circle.fill",
                            prominent: false,
                            fillsWidth: true
                        )
                    }
                    .buttonStyle(.glass)
                    .tint(.blue)
                    .controlSize(.large)
                    .disabled(resolvedCoordinate == nil)
                }
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)
        }
    }
}
