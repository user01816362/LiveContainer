//
//  LCAgentToolHelpers.swift
//  LiveContainerSwiftUI
//
//  Shared JSON Schema builders, argument parsers, outcome constructors,
//  UTF-8 truncation, and byte formatting helpers for AI Agent tools.
//

import Foundation

enum LCAgentToolHelpers {
    // MARK: - JSON Schema Builders

    static func schema(
        properties: [String: LCJSONValue],
        required: [String] = []
    ) -> [String: LCJSONValue] {
        var dict: [String: LCJSONValue] = [
            "type": .string("object"),
            "properties": .object(properties)
        ]
        if !required.isEmpty {
            dict["required"] = .array(required.map { .string($0) })
        }
        return dict
    }

    static func prop(_ type: String, description: String) -> LCJSONValue {
        .object([
            "type": .string(type),
            "description": .string(description)
        ])
    }

    static func prop(_ type: String, _ description: String) -> LCJSONValue {
        prop(type, description: description)
    }

    static func enumProp(_ type: String = "string", values: [String], description: String) -> LCJSONValue {
        .object([
            "type": .string(type),
            "enum": .array(values.map { .string($0) }),
            "description": .string(description)
        ])
    }

    static func enumProp(_ values: [String], _ description: String) -> LCJSONValue {
        enumProp("string", values: values, description: description)
    }

    // MARK: - Argument & Outcome Helpers

    static func trimmedArg(_ key: String, from args: [String: LCJSONValue]) -> String {
        (args[key]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func trimmedArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        trimmedArg(key, from: args)
    }

    static func errorOutcome(_ message: String, isError: Bool = true) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(content: message, isError: isError)
    }

    static func jsonOutcome(_ object: [String: Any]) -> LCAgentToolExecutionOutcome {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.prettyPrinted, .sortedKeys]
              ),
              let text = String(data: data, encoding: .utf8) else {
            return errorOutcome("Failed to serialize tool JSON response.")
        }
        return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: text))
    }

    // MARK: - Output Truncation & Formatting

    static func truncateUTF8Bytes(_ text: String, maxBytes: Int, label: String? = nil) -> String {
        let limit = max(64, maxBytes)
        guard text.utf8.count > limit else { return text }
        let suffix: String
        if let label {
            suffix = "\n… [truncated to \(label)]"
        } else {
            suffix = "\n… [truncated to \(limit) bytes]"
        }
        let budget = max(0, limit - suffix.utf8.count)
        var currentIndex = text.startIndex
        var byteCount = 0
        while currentIndex < text.endIndex {
            let nextIndex = text.index(after: currentIndex)
            let charBytes = text[currentIndex..<nextIndex].utf8.count
            if byteCount + charBytes > budget {
                break
            }
            byteCount += charBytes
            currentIndex = nextIndex
        }
        return String(text[..<currentIndex]) + suffix
    }

    static func formatBytes(_ bytes: Int64) -> String {
        LCSharedFormatters.formatBytes(bytes)
    }
}
