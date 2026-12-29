//  LCLinuxDiagnosticMessage.swift
//  LiveContainerSwiftUI
//
//  Human-readable diagnostics for Linux errors: unwraps underlying errors,
//  explains POSIX errno, DecodingError paths and HTTP status, and strips
//  credentials and query strings from URLs before anything is shown or copied.

import Foundation

enum LCLinuxDiagnosticMessage {
    static func describe(_ error: any Error, context: String? = nil) -> String {
        var lines: [String] = []
        if let context, !context.isEmpty {
            lines.append(context)
        }
        var visited: Set<ObjectIdentifier> = []
        collect(error, into: &lines, visited: &visited)
        let unique = Array(NSOrderedSet(array: lines).array as? [String] ?? lines)
        return unique.joined(separator: "\n")
    }

    private static func collect(
        _ error: any Error,
        into lines: inout [String],
        visited: inout Set<ObjectIdentifier>
    ) {
        // Class-based errors can reference each other in a cycle.
        if Mirror(reflecting: error).displayStyle == .class {
            let object = error as AnyObject
            guard visited.insert(ObjectIdentifier(object)).inserted else { return }
        }
        if let localized = error as? LocalizedError, let description = localized.errorDescription, !description.isEmpty {
            lines.append(sanitize(description))
        } else {
            lines.append(sanitize(String(describing: error)))
        }

        if let decoding = error as? DecodingError {
            switch decoding {
            case let .keyNotFound(key, context):
                lines.append("Missing key '\(key.stringValue)' at \(path(context.codingPath))")
            case let .typeMismatch(type, context):
                lines.append("Expected \(type) at \(path(context.codingPath))")
            case let .valueNotFound(type, context):
                lines.append("Missing \(type) at \(path(context.codingPath))")
            case let .dataCorrupted(context):
                lines.append("Corrupted data at \(path(context.codingPath))")
            @unknown default:
                break
            }
        }
        if let urlError = error as? URLError {
            lines.append("URL error \(urlError.code.rawValue): \(urlError.localizedDescription)")
        }
        if let posix = error as? POSIXError {
            lines.append("errno \(posix.code.rawValue): \(String(cString: strerror(posix.code.rawValue)))")
        }
        let underlying = Mirror(reflecting: error).children
            .compactMap { $0.value as? any Error }
        for child in underlying {
            collect(child, into: &lines, visited: &visited)
        }
    }

    private static func path(_ codingPath: [CodingKey]) -> String {
        codingPath.isEmpty ? "<root>" : codingPath.map(\.stringValue).joined(separator: ".")
    }

    private static func sanitize(_ text: String) -> String {
        guard let range = text.range(of: "https?://", options: .regularExpression),
              let token = text[range.lowerBound...].split(whereSeparator: \.isWhitespace).first,
              let url = URL(string: String(token)) else {
            return text
        }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.user = nil
        components?.password = nil
        components?.query = nil
        components?.fragment = nil
        guard let clean = components?.string else { return text }
        return text.replacingOccurrences(of: url.absoluteString, with: clean)
    }
}
