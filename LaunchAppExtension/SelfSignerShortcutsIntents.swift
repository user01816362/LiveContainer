//
//  SelfSignerShortcutsIntents.swift
//  LaunchAppExtension
//
//  Shortcuts-discoverable App Intents for SelfSigner refresh and Location Simulation.
//  Forwards requests to the main LiveContainer app via `livecontainer://selfsigner?...`.
//

import AppIntents
import Foundation

// MARK: - Localized Error Wrapper

private struct SelfSignerShortcutError: LocalizedError, CustomLocalizedStringResourceConvertible, Sendable {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }

    var localizedStringResource: LocalizedStringResource {
        LocalizedStringResource(stringLiteral: message)
    }
}

// MARK: - URL Bridge Coordinator

private actor SelfSignerURLLaunchCoordinator {
    static let shared = SelfSignerURLLaunchCoordinator()
    private var ext: NSExtension?

    func openURL(_ targetURL: URL) async throws {
        let extensionInstance: NSExtension
        if let existing = ext {
            extensionInstance = existing
        } else {
            do {
                let baseID = ((Bundle.main.bundleIdentifier ?? "") as NSString).deletingPathExtension as NSString
                let created = try NSExtension(identifier: baseID.appendingPathExtension("ShareExtension"))
                ext = created
                extensionInstance = created
            } catch {
                NSLog("Failed to start ShareExtension for SelfSigner shortcut: \(error)")
                throw SelfSignerShortcutError(
                    "Failed to launch LiveContainer (\(error.localizedDescription)). Ensure LiveContainer is installed with ShareExtension and LaunchAppExtension enabled."
                )
            }
        }

        let extensionItem = NSExtensionItem()
        extensionItem.userInfo = ["url": targetURL]
        _ = await extensionInstance.beginRequest(withInputItems: [extensionItem])
    }
}

private func buildSelfSignerURL(action: String, extraQueryItems: [URLQueryItem] = []) throws -> URL {
    var components = URLComponents()
    components.scheme = "livecontainer"
    components.host = "selfsigner"
    components.queryItems = [URLQueryItem(name: "action", value: action)] + extraQueryItems
    guard let url = components.url else {
        throw SelfSignerShortcutError("Unable to construct LiveContainer SelfSigner URL.")
    }
    return url
}

// MARK: - Refresh LiveContainer Shortcut Intent

struct RefreshLiveContainerShortcutIntent: AppIntent {
    static let title: LocalizedStringResource = "Refresh LiveContainer"
    static let description = IntentDescription(
        "Refreshes LiveContainer's signing profile and certificate over the local loopback tunnel."
    )
    static var supportedModes: IntentModes { .background }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let url = try buildSelfSignerURL(action: "refresh-self")
        try await SelfSignerURLLaunchCoordinator.shared.openURL(url)
        return .result(dialog: "Refreshing LiveContainer…")
    }
}

// MARK: - Refresh All Sideloaded Apps Shortcut Intent

struct RefreshAllSideloadedAppsShortcutIntent: AppIntent {
    static let title: LocalizedStringResource = "Refresh All Sideloaded Apps"
    static let description = IntentDescription(
        "Refreshes LiveContainer and all tracked sideloaded apps over the local loopback tunnel."
    )
    static var supportedModes: IntentModes { .background }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let url = try buildSelfSignerURL(action: "refresh-all")
        try await SelfSignerURLLaunchCoordinator.shared.openURL(url)
        return .result(dialog: "Refreshing all sideloaded apps…")
    }
}

// MARK: - Set Simulated Location Shortcut Intent

struct SetSimulatedLocationShortcutIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Simulated Location"
    static let description = IntentDescription(
        "Simulates GPS coordinates on this device using the mounted Developer Disk Image."
    )
    static var supportedModes: IntentModes { .background }

    @Parameter(title: "Latitude")
    var latitude: Double

    @Parameter(title: "Longitude")
    var longitude: Double

    @Parameter(title: "Label")
    var label: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Simulate location at \(\.$latitude), \(\.$longitude)") {
            \.$label
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard latitude.isFinite, longitude.isFinite,
              (-90.0...90.0).contains(latitude),
              (-180.0...180.0).contains(longitude) else {
            throw SelfSignerShortcutError(
                "Coordinates out of range. Latitude must be -90...90 and longitude -180...180."
            )
        }

        var items: [URLQueryItem] = [
            URLQueryItem(name: "lat", value: String(latitude)),
            URLQueryItem(name: "lon", value: String(longitude))
        ]
        let trimmedLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedLabel, !trimmedLabel.isEmpty {
            items.append(URLQueryItem(name: "label", value: trimmedLabel))
        }

        let url = try buildSelfSignerURL(action: "set-location", extraQueryItems: items)
        try await SelfSignerURLLaunchCoordinator.shared.openURL(url)

        let coordText = String(format: "%.4f, %.4f", latitude, longitude)
        if let trimmedLabel, !trimmedLabel.isEmpty {
            return .result(dialog: "Simulating location at \(trimmedLabel) (\(coordText))…")
        }
        return .result(dialog: "Simulating location at \(coordText)…")
    }
}

// MARK: - Clear Simulated Location Shortcut Intent

struct ClearSimulatedLocationShortcutIntent: AppIntent {
    static let title: LocalizedStringResource = "Clear Simulated Location"
    static let description = IntentDescription(
        "Stops GPS location simulation and restores the device's real location."
    )
    static var supportedModes: IntentModes { .background }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let url = try buildSelfSignerURL(action: "clear-location")
        try await SelfSignerURLLaunchCoordinator.shared.openURL(url)
        return .result(dialog: "Clearing simulated location…")
    }
}
