import Foundation

struct LCStoreTestFlightApp: Identifiable, Sendable, Hashable {
    let bundleIdentifier: String
    let name: String
    let appID: String

    var id: String { bundleIdentifier }
}

enum LCStoreTestFlightCatalog {
    static func decode(_ data: Data) throws -> [LCStoreTestFlightApp] {
        let root = try JSONSerialization.jsonObject(with: data)
        var apps: [String: LCStoreTestFlightApp] = [:]

        func visit(_ value: Any, inheritedID: String? = nil, inheritedName: String? = nil) {
            if let values = value as? [Any] {
                values.forEach { visit($0, inheritedID: inheritedID, inheritedName: inheritedName) }
                return
            }
            guard let object = value as? [String: Any] else { return }
            let localID = ["appAdamId", "adamId", "appId"].compactMap { key -> String? in
                guard let value = object[key] else { return nil }
                if let text = value as? String, !text.isEmpty { return text }
                return (value as? NSNumber)?.stringValue
            }.first
            let appID = localID ?? inheritedID
            let ownName = ["appName", "name", "title"].compactMap { object[$0] as? String }.first
            let name = localID != nil || inheritedID == nil
                ? ownName ?? inheritedName
                : inheritedName ?? ownName

            if let bundle = (object["bundleId"] ?? object["bundleIdentifier"]) as? String,
               isValidBundleIdentifier(bundle), let appID {
                apps[bundle] = LCStoreTestFlightApp(
                    bundleIdentifier: bundle,
                    name: name ?? bundle,
                    appID: appID
                )
            }
            for child in object.values {
                visit(child, inheritedID: appID, inheritedName: name)
            }
        }

        visit(root)
        return apps.values.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private static func isValidBundleIdentifier(_ value: String) -> Bool {
        value.range(
            of: #"^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$"#,
            options: .regularExpression
        ) != nil
    }
}
