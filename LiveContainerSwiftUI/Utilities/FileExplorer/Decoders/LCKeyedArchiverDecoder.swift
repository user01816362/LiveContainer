//
//  LCKeyedArchiverDecoder.swift
//  LiveContainerSwiftUI
//
//  Pure-Swift, cycle-safe NSKeyedArchiver unwrapper that resolves CF$UID
//  references (both CFKeyedArchiverUID opaque objects and XML CF$UID dicts)
//  without using any private APIs.
//

import CoreFoundation
import Foundation

/// Decodes `NSKeyedArchiver` property list graphs into human-readable Swift collections.
enum LCKeyedArchiverDecoder {
    private static let maxResolvedNodes = 4096

    /// Returns `true` when `plist` has the standard `NSKeyedArchiver` structure
    /// (`$archiver`, `$objects`, `$top`).
    static func isKeyedArchive(_ plist: Any) -> Bool {
        guard let dict = plist as? [String: Any],
              let archiver = dict["$archiver"] as? String,
              archiver == "NSKeyedArchiver",
              dict["$objects"] is [Any],
              dict["$top"] is [String: Any] else {
            return false
        }
        return true
    }

    /// Recursively resolves `$top` and `CF$UID` references in an `NSKeyedArchiver`
    /// plist graph into readable dictionaries, arrays, strings, dates, and data.
    /// Returns `plist` unchanged if it is not a keyed archive.
    static func unwrap(_ plist: Any, maxDepth: Int = 12) -> Any {
        guard let dict = plist as? [String: Any],
              let archiver = dict["$archiver"] as? String,
              archiver == "NSKeyedArchiver",
              let objects = dict["$objects"] as? [Any],
              let top = dict["$top"] as? [String: Any] else {
            return plist
        }

        let depthLimit = max(1, min(maxDepth, 32))
        var visited = Set<Int>()
        var budget = maxResolvedNodes

        var resolvedTop: [String: Any] = [:]
        resolvedTop.reserveCapacity(top.count)
        for (key, value) in top {
            resolvedTop[key] = resolveValue(
                value,
                objects: objects,
                depth: 0,
                maxDepth: depthLimit,
                visited: &visited,
                budget: &budget
            )
        }

        if resolvedTop.count == 1, let rootValue = resolvedTop["root"] {
            return rootValue
        }
        return resolvedTop
    }

    // MARK: - UID Extraction (Public CF + XML Dict)

    /// Extracts the integer UID index from either an XML `["CF$UID": N]` dictionary
    /// or a binary-plist `CFKeyedArchiverUID` opaque CoreFoundation object.
    private static func extractUID(from value: Any) -> Int? {
        if let dict = value as? [String: Any] {
            guard dict.count == 1, let rawUID = dict["CF$UID"] else { return nil }
            return intValue(from: rawUID)
        }
        // Skip common Swift/Foundation value types before querying CFTypeID.
        if value is String || value is Int || value is UInt || value is Double || value is Bool
            || value is Data || value is Date || value is [Any] {
            return nil
        }

        let cfObj = value as AnyObject
        guard let typeName = CFCopyTypeIDDescription(CFGetTypeID(cfObj)) as String?,
              typeName == "CFKeyedArchiverUID" else {
            return nil
        }
        let desc = String(describing: cfObj)
        return parseUIDFromDescription(desc)
    }

    private static func intValue(from raw: Any) -> Int? {
        if let i = raw as? Int { return i }
        if let u = raw as? UInt { return Int(exactly: u) }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
            return num.intValue
        }
        return nil
    }

    private static func parseUIDFromDescription(_ description: String) -> Int? {
        guard let marker = description.range(of: "value = ") else { return nil }
        let suffix = description[marker.upperBound...]
        let digits = suffix.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return Int(digits)
    }

    // MARK: - Recursive Resolution

    private static func resolveValue(
        _ value: Any,
        objects: [Any],
        depth: Int,
        maxDepth: Int,
        visited: inout Set<Int>,
        budget: inout Int
    ) -> Any {
        if let uid = extractUID(from: value) {
            return resolveUID(uid, objects: objects, depth: depth, maxDepth: maxDepth, visited: &visited, budget: &budget)
        }
        guard depth < maxDepth else {
            return "<Max Depth Reached>"
        }
        if let array = value as? [Any] {
            return array.map {
                resolveValue($0, objects: objects, depth: depth + 1, maxDepth: maxDepth, visited: &visited, budget: &budget)
            }
        }
        if let dict = value as? [String: Any] {
            return resolveArchivedObject(dict, objects: objects, depth: depth, maxDepth: maxDepth, visited: &visited, budget: &budget)
        }
        return value
    }

    private static func resolveUID(
        _ uid: Int,
        objects: [Any],
        depth: Int,
        maxDepth: Int,
        visited: inout Set<Int>,
        budget: inout Int
    ) -> Any {
        guard uid >= 0, uid < objects.count else {
            return "<Invalid UID #\(uid)>"
        }
        if uid == 0, let sentinel = objects[0] as? String, sentinel == "$null" {
            return "$null"
        }
        if visited.contains(uid) {
            return "<Cycle -> UID #\(uid)>"
        }
        guard depth < maxDepth else {
            return "<Max Depth UID #\(uid)>"
        }
        guard budget > 0 else {
            return "<Truncated UID #\(uid)>"
        }
        budget -= 1

        visited.insert(uid)
        defer { visited.remove(uid) }

        return resolveValue(
            objects[uid],
            objects: objects,
            depth: depth + 1,
            maxDepth: maxDepth,
            visited: &visited,
            budget: &budget
        )
    }

    private static func resolveClassName(from dict: [String: Any], objects: [Any]) -> String? {
        guard let classRef = dict["$class"],
              let classUID = extractUID(from: classRef),
              classUID >= 0, classUID < objects.count,
              let classDict = objects[classUID] as? [String: Any] else {
            return nil
        }
        if let name = classDict["$classname"] as? String, !name.isEmpty {
            return name
        }
        if let classes = classDict["$classes"] as? [String], let first = classes.first, !first.isEmpty {
            return first
        }
        return nil
    }

    private static func resolveArchivedObject(
        _ dict: [String: Any],
        objects: [Any],
        depth: Int,
        maxDepth: Int,
        visited: inout Set<Int>,
        budget: inout Int
    ) -> Any {
        let className = resolveClassName(from: dict, objects: objects)

        // Unwrap standard Foundation archived wrappers cleanly
        switch className {
        case "NSString", "NSMutableString":
            if let str = dict["NS.string"] as? String {
                return str
            }
        case "NSData", "NSMutableData":
            if let data = dict["NS.data"] as? Data {
                return data
            }
            if let bytes = dict["NS.bytes"] as? Data {
                return bytes
            }
        case "NSDate":
            if let seconds = doubleValue(from: dict["NS.time"]) {
                return Date(timeIntervalSinceReferenceDate: seconds)
            }
        case "NSNull":
            return "$null"
        case "NSUUID":
            if let uuidData = dict["NS.uuidbytes"] as? Data, uuidData.count == 16 {
                let bytes = Array(uuidData)
                let uuid = UUID(uuid: (
                    bytes[0], bytes[1], bytes[2], bytes[3],
                    bytes[4], bytes[5], bytes[6], bytes[7],
                    bytes[8], bytes[9], bytes[10], bytes[11],
                    bytes[12], bytes[13], bytes[14], bytes[15]
                ))
                return uuid.uuidString
            }
        case "NSURL":
            return resolveNSURL(dict, objects: objects, depth: depth, maxDepth: maxDepth, visited: &visited, budget: &budget)
        case "NSArray", "NSMutableArray", "NSSet", "NSMutableSet", "NSOrderedSet", "NSMutableOrderedSet":
            if let items = extractSequentialObjects(from: dict) {
                return items.map {
                    resolveValue($0, objects: objects, depth: depth + 1, maxDepth: maxDepth, visited: &visited, budget: &budget)
                }
            }
        case "NSDictionary", "NSMutableDictionary":
            if let pairs = extractKeyValuePairs(from: dict) {
                var result: [String: Any] = [:]
                result.reserveCapacity(pairs.count)
                for (rawKey, rawVal) in pairs {
                    let resolvedKey = resolveValue(rawKey, objects: objects, depth: depth + 1, maxDepth: maxDepth, visited: &visited, budget: &budget)
                    let resolvedVal = resolveValue(rawVal, objects: objects, depth: depth + 1, maxDepth: maxDepth, visited: &visited, budget: &budget)
                    let keyString = (resolvedKey as? String) ?? String(describing: resolvedKey)
                    result[keyString] = resolvedVal
                }
                return result
            }
        default:
            break
        }

        // Generic archived object or plain dictionary
        var out: [String: Any] = [:]
        out.reserveCapacity(dict.count)
        if let className {
            out["$class"] = className
        }
        for (key, value) in dict where key != "$class" {
            out[key] = resolveValue(value, objects: objects, depth: depth + 1, maxDepth: maxDepth, visited: &visited, budget: &budget)
        }
        return out
    }

    private static func resolveNSURL(
        _ dict: [String: Any],
        objects: [Any],
        depth: Int,
        maxDepth: Int,
        visited: inout Set<Int>,
        budget: inout Int
    ) -> Any {
        let rel = dict["NS.relative"].map {
            resolveValue($0, objects: objects, depth: depth + 1, maxDepth: maxDepth, visited: &visited, budget: &budget)
        } as? String
        let base = dict["NS.base"].map {
            resolveValue($0, objects: objects, depth: depth + 1, maxDepth: maxDepth, visited: &visited, budget: &budget)
        } as? String

        if let rel, rel != "$null" {
            if let base, base != "$null", let baseURL = URL(string: base),
               let full = URL(string: rel, relativeTo: baseURL)?.absoluteString {
                return full
            }
            return rel
        }
        if let base, base != "$null" {
            return base
        }
        return ["$class": "NSURL"]
    }

    private static func extractSequentialObjects(from dict: [String: Any]) -> [Any]? {
        if let array = dict["NS.objects"] as? [Any] {
            return array
        }
        var indexed: [(Int, Any)] = []
        for (key, val) in dict where key.hasPrefix("NS.object.") {
            if let idx = Int(key.dropFirst("NS.object.".count)) {
                indexed.append((idx, val))
            }
        }
        guard !indexed.isEmpty else { return nil }
        return indexed.sorted { $0.0 < $1.0 }.map(\.1)
    }

    private static func extractKeyValuePairs(from dict: [String: Any]) -> [(Any, Any)]? {
        if let keys = dict["NS.keys"] as? [Any],
           let vals = dict["NS.objects"] as? [Any],
           keys.count == vals.count {
            return Array(zip(keys, vals))
        }
        var keysByIdx: [Int: Any] = [:]
        var valsByIdx: [Int: Any] = [:]
        for (k, v) in dict {
            if k.hasPrefix("NS.key."), let idx = Int(k.dropFirst("NS.key.".count)) {
                keysByIdx[idx] = v
            } else if k.hasPrefix("NS.object."), let idx = Int(k.dropFirst("NS.object.".count)) {
                valsByIdx[idx] = v
            }
        }
        guard !keysByIdx.isEmpty else { return nil }
        return keysByIdx.keys.sorted().compactMap { idx in
            guard let k = keysByIdx[idx], let v = valsByIdx[idx] else { return nil }
            return (k, v)
        }
    }

    private static func doubleValue(from raw: Any?) -> Double? {
        guard let raw else { return nil }
        if let d = raw as? Double { return d }
        if let f = raw as? Float { return Double(f) }
        if let i = raw as? Int { return Double(i) }
        if let num = raw as? NSNumber { return num.doubleValue }
        return nil
    }
}
