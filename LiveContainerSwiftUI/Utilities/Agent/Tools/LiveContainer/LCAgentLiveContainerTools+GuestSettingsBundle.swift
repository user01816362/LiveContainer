//
//  LCAgentLiveContainerTools+GuestSettingsBundle.swift
//  LiveContainerSwiftUI
//
//  Guest app Settings.bundle preferences reader/writer bridge.
//

import Foundation

extension LCAgentLiveContainerTools {
    // MARK: - Guest App Settings.bundle Preferences Bridge

    private struct GuestPreferenceSpecifier {
        let key: String
        let type: String
        let title: String
        let pane: String
        let suiteName: String
        let defaultValue: Any?
        let trueValue: Any?
        let falseValue: Any?
        let values: [Any]?
        let titles: [String]?
        let minimumValue: Float?
        let maximumValue: Float?
    }

    @MainActor
    private static func loadGuestSettingsBundleSpecifiers(
        bundlePath: String,
        bundleId: String
    ) -> [GuestPreferenceSpecifier] {
        let settingsBundleURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
            .appendingPathComponent("Settings.bundle", isDirectory: true)
        guard let settingsBundle = Bundle(url: settingsBundleURL) else {
            return []
        }
        let enBundle = settingsBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:))
        var result: [GuestPreferenceSpecifier] = []
        var visited = Set<String>()

        func localize(_ raw: String, table: String?) -> String {
            guard let table, !table.isEmpty else { return raw }
            let localized = NSLocalizedString(raw, tableName: table, bundle: settingsBundle, comment: "")
            if localized != raw { return localized }
            if let fallback = enBundle?.localizedString(forKey: raw, value: nil, table: table) {
                return fallback
            }
            return raw
        }

        func walk(plistName: String, depth: Int) {
            guard depth < 8 else { return }
            let normalizedName = plistName.hasSuffix(".plist") ? String(plistName.dropLast(6)) : plistName
            guard !normalizedName.isEmpty, visited.insert(normalizedName.lowercased()).inserted else { return }
            let plistURL = settingsBundleURL.appendingPathComponent(normalizedName).appendingPathExtension("plist")
            guard let dict = NSDictionary(contentsOf: plistURL) as? [String: Any],
                  let items = dict["PreferenceSpecifiers"] as? [[String: Any]] else {
                return
            }
            let suiteName = (dict["ApplicationGroupContainerIdentifier"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? bundleId
            let table = dict["StringsTable"] as? String

            for item in items {
                guard let type = item["Type"] as? String else { continue }
                if type == "PSChildPaneSpecifier" {
                    if let file = item["File"] as? String, !file.isEmpty {
                        walk(plistName: file, depth: depth + 1)
                    }
                    continue
                }
                guard type == "PSTitleValueSpecifier"
                    || type == "PSTextFieldSpecifier"
                    || type == "PSMultiValueSpecifier"
                    || type == "PSRadioGroupSpecifier"
                    || type == "PSToggleSwitchSpecifier"
                    || type == "PSSliderSpecifier",
                    let key = item["Key"] as? String, !key.isEmpty else {
                    continue
                }
                let rawTitle = (item["Title"] as? String) ?? key
                let rawTitles = item["Titles"] as? [String]
                let localizedTitles = rawTitles?.map { localize($0, table: table) }
                let minVal = (item["MinimumValue"] as? NSNumber)?.floatValue
                let maxVal = (item["MaximumValue"] as? NSNumber)?.floatValue

                result.append(GuestPreferenceSpecifier(
                    key: key,
                    type: type,
                    title: localize(rawTitle, table: table),
                    pane: normalizedName,
                    suiteName: suiteName,
                    defaultValue: item["DefaultValue"],
                    trueValue: item["TrueValue"],
                    falseValue: item["FalseValue"],
                    values: item["Values"] as? [Any],
                    titles: localizedTitles,
                    minimumValue: minVal,
                    maximumValue: maxVal
                ))
            }
        }

        walk(plistName: "Root", depth: 0)
        return result
    }

    @MainActor
    static func readGuestSettingsBundleLines(
        bundlePath: String,
        bundleId: String,
        containerURL: URL
    ) -> [String] {
        let specs = loadGuestSettingsBundleSpecifiers(bundlePath: bundlePath, bundleId: bundleId)
        guard !specs.isEmpty else { return [] }

        var defaultsCache: [String: UserDefaults] = [:]
        var lines: [String] = []
        for spec in specs.prefix(80) {
            let defaults: UserDefaults?
            if let cached = defaultsCache[spec.suiteName] {
                defaults = cached
            } else if let created = UserDefaults()._init(withSuiteName: spec.suiteName, container: containerURL) {
                defaultsCache[spec.suiteName] = created
                defaults = created
            } else {
                defaults = nil
            }
            let stored = defaults?.object(forKey: spec.key)
            let currentDesc = stored.map(formatPreferenceValue) ?? "(default: \(spec.defaultValue.map(formatPreferenceValue) ?? "nil"))"
            var meta: [String] = [spec.type]
            if !spec.title.isEmpty && spec.title != spec.key {
                meta.append("title='\(spec.title)'")
            }
            if let vals = spec.values, !vals.isEmpty {
                let preview = vals.prefix(8).map(formatPreferenceValue).joined(separator: "|")
                meta.append("values=[\(preview)\(vals.count > 8 ? "|…" : "")]")
            }
            if let minV = spec.minimumValue, let maxV = spec.maximumValue {
                meta.append("range=\(minV)...\(maxV)")
            }
            lines.append("  - \(spec.key) = \(currentDesc) (\(meta.joined(separator: ", ")))")
        }
        if specs.count > 80 {
            lines.append("  … and \(specs.count - 80) more preference key(s).")
        }
        return lines
    }

    @MainActor
    static func applyGuestSettingsBundleUpdates(
        updates: [String: LCJSONValue],
        bundlePath: String,
        bundleId: String,
        containerURL: URL,
        changes: inout [String],
        unchanged: inout [String],
        errors: inout [String]
    ) {
        let specs = loadGuestSettingsBundleSpecifiers(bundlePath: bundlePath, bundleId: bundleId)
        guard !specs.isEmpty else {
            errors.append("app_preferences: this app has no Settings.bundle preferences.")
            return
        }
        let specByKey = Dictionary(specs.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var defaultsCache: [String: UserDefaults] = [:]

        for prefKey in updates.keys.sorted() {
            let jsonVal = updates[prefKey]!
            guard let spec = specByKey[prefKey] else {
                errors.append("app_preferences.\(prefKey): unknown Settings.bundle preference key.")
                continue
            }
            if spec.type == "PSTitleValueSpecifier" {
                errors.append("app_preferences.\(prefKey): PSTitleValueSpecifier is read-only.")
                continue
            }
            let defaults: UserDefaults
            if let cached = defaultsCache[spec.suiteName] {
                defaults = cached
            } else if let created = UserDefaults()._init(withSuiteName: spec.suiteName, container: containerURL) {
                defaultsCache[spec.suiteName] = created
                defaults = created
            } else {
                errors.append("app_preferences.\(prefKey): failed to open UserDefaults store for suite '\(spec.suiteName)'.")
                continue
            }

            let beforeObj = defaults.object(forKey: prefKey)
            let beforeDesc = beforeObj.map(formatPreferenceValue) ?? "(default)"

            if case .null = jsonVal {
                if beforeObj == nil {
                    unchanged.append("app_preferences.\(prefKey): (default)")
                } else {
                    defaults.removeObject(forKey: prefKey)
                    changes.append("app_preferences.\(prefKey): \(beforeDesc) -> (default)")
                }
                continue
            }

            let resolvedObj: Any?
            switch spec.type {
            case "PSToggleSwitchSpecifier":
                if let b = jsonVal.boolValue {
                    if b {
                        resolvedObj = spec.trueValue ?? true
                    } else {
                        resolvedObj = spec.falseValue ?? false
                    }
                } else {
                    let candidate = jsonVal.toFoundationObject()
                    if let tv = spec.trueValue, preferenceValuesEqual(candidate, tv) {
                        resolvedObj = tv
                    } else if let fv = spec.falseValue, preferenceValuesEqual(candidate, fv) {
                        resolvedObj = fv
                    } else {
                        errors.append("app_preferences.\(prefKey): expected boolean for PSToggleSwitchSpecifier.")
                        continue
                    }
                }

            case "PSTextFieldSpecifier":
                if let s = jsonVal.stringValue {
                    resolvedObj = s
                } else if let i = jsonVal.intValue {
                    resolvedObj = String(i)
                } else if let d = jsonVal.doubleValue {
                    resolvedObj = String(d)
                } else {
                    errors.append("app_preferences.\(prefKey): expected string for PSTextFieldSpecifier.")
                    continue
                }

            case "PSSliderSpecifier":
                guard let d = jsonVal.doubleValue, d.isFinite else {
                    errors.append("app_preferences.\(prefKey): expected numeric value for PSSliderSpecifier.")
                    continue
                }
                let f = Float(d)
                if let minV = spec.minimumValue, f < minV {
                    errors.append("app_preferences.\(prefKey): value \(f) is below minimum \(minV).")
                    continue
                }
                if let maxV = spec.maximumValue, f > maxV {
                    errors.append("app_preferences.\(prefKey): value \(f) exceeds maximum \(maxV).")
                    continue
                }
                resolvedObj = f

            case "PSMultiValueSpecifier", "PSRadioGroupSpecifier":
                guard let allowed = spec.values, !allowed.isEmpty else {
                    resolvedObj = jsonVal.toFoundationObject()
                    break
                }
                let candidate = jsonVal.toFoundationObject()
                if let direct = allowed.first(where: { preferenceValuesEqual(candidate, $0) }) {
                    resolvedObj = direct
                } else if let strCandidate = jsonVal.stringValue,
                          let titles = spec.titles,
                          let idx = titles.firstIndex(where: { $0.caseInsensitiveCompare(strCandidate) == .orderedSame }),
                          idx < allowed.count {
                    resolvedObj = allowed[idx]
                } else if let strCandidate = jsonVal.stringValue,
                          let strMatch = allowed.first(where: { formatPreferenceValue($0).caseInsensitiveCompare(strCandidate) == .orderedSame }) {
                    resolvedObj = strMatch
                } else {
                    let allowedDesc = allowed.map(formatPreferenceValue).joined(separator: ", ")
                    errors.append("app_preferences.\(prefKey): invalid value. Allowed: [\(allowedDesc)].")
                    continue
                }

            default:
                resolvedObj = jsonVal.toFoundationObject()
            }

            guard let valueToWrite = resolvedObj else { continue }
            if let beforeObj, preferenceValuesEqual(beforeObj, valueToWrite) {
                unchanged.append("app_preferences.\(prefKey): \(formatPreferenceValue(valueToWrite))")
            } else {
                defaults.set(valueToWrite, forKey: prefKey)
                changes.append("app_preferences.\(prefKey): \(beforeDesc) -> \(formatPreferenceValue(valueToWrite))")
            }
        }
    }

    private static func preferenceValuesEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        if let l = lhs as? NSObject, let r = rhs as? NSObject {
            return l.isEqual(r)
        }
        return String(describing: lhs) == String(describing: rhs)
    }

    private static func formatPreferenceValue(_ value: Any) -> String {
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? "true" : "false"
            }
            return num.stringValue
        }
        if let str = value as? String {
            return "\"\(str)\""
        }
        return String(describing: value)
    }
}
