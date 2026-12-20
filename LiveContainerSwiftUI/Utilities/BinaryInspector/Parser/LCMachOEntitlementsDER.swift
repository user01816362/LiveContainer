//
//  LCMachOEntitlementsDER.swift
//  LiveContainerSwiftUI
//
//  Pure-Swift ASN.1 DER entitlements decoder (`0xfade7172`).
//

import Foundation

extension LCMachOParser {
    // MARK: - Pure-Swift ASN.1 DER Entitlements Decoder

    private static let maxDERDepth = 16
    private static let maxDERContainerItems = 4096

    private struct DERElement {
        let tagClass: UInt8
        let isConstructed: Bool
        let tagNumber: UInt32
        let contentRange: Range<Int>
        let nextOffset: Int
    }

    /// Decodes Apple's ASN.1 DER entitlements payload (`0xfade7172`) into an XML plist string
    /// and property-list dictionary. Supports Apple's `APPLICATION [16]` (`0x70`) wrapper
    /// containing version integer + `CONTEXT [16]` (`0xB0`) / `SET` (`0x31`) / `SEQUENCE` (`0x30`)
    /// key-value pairs, as well as standalone `SEQUENCE` / `SET` / `CONTEXT [16]` containers.
    static func decodeDEREntitlements(_ data: Data) -> (xml: String, dict: [String: Any])? {
        guard !data.isEmpty else { return nil }
        let start = data.startIndex
        let end = data.endIndex
        guard let outer = readDERElement(data, at: start, end: end) else { return nil }

        let dict: [String: Any]?
        if outer.tagClass == 1 && outer.isConstructed && outer.tagNumber == 16 {
            // Apple CoreEntitlements format: APPLICATION [16] (0x70) { INTEGER version, CONTEXT[16]/SET/SEQUENCE items }
            dict = parseOuterEntitlementContainer(data, range: outer.contentRange)
        } else if outer.tagClass == 0 && outer.isConstructed && outer.tagNumber == 16 {
            // Outer SEQUENCE (0x30): either { INTEGER version, itemsContainer } or direct key-value SEQUENCE items
            dict = parseOuterEntitlementContainer(data, range: outer.contentRange)
                ?? parseDERDictionary(data, range: outer.contentRange, depth: 0)
        } else if (outer.tagClass == 0 && outer.isConstructed && outer.tagNumber == 17)
            || (outer.tagClass == 2 && outer.isConstructed && outer.tagNumber == 16) {
            // Outer SET (0x31) or CONTEXT [16] (0xB0)
            dict = parseDERDictionary(data, range: outer.contentRange, depth: 0)
        } else {
            dict = nil
        }

        guard let dict else { return nil }
        guard let xmlData = try? PropertyListSerialization.data(
            fromPropertyList: dict,
            format: .xml,
            options: 0
        ),
        let xmlString = String(data: xmlData, encoding: .utf8) else {
            return nil
        }
        return (xmlString, dict)
    }

    private static func parseOuterEntitlementContainer(_ data: Data, range: Range<Int>) -> [String: Any]? {
        guard let first = readDERElement(data, at: range.lowerBound, end: range.upperBound) else {
            return nil
        }
        // Standard format: INTEGER version followed by items container (CONTEXT [16], SET, or SEQUENCE)
        if first.tagClass == 0 && !first.isConstructed && first.tagNumber == 2 {
            guard let itemsContainer = readDERElement(data, at: first.nextOffset, end: range.upperBound),
                  itemsContainer.isConstructed else {
                return nil
            }
            return parseDERDictionary(data, range: itemsContainer.contentRange, depth: 0)
        }
        // Fallback: items container directly without leading version integer
        if first.isConstructed && (
            (first.tagClass == 2 && first.tagNumber == 16)
            || (first.tagClass == 0 && (first.tagNumber == 17 || first.tagNumber == 16))
        ) {
            return parseDERDictionary(data, range: first.contentRange, depth: 0)
        }
        return nil
    }

    private static func readDERElement(_ data: Data, at offset: Int, end: Int) -> DERElement? {
        guard offset >= data.startIndex, offset < end, end <= data.endIndex else { return nil }
        var pos = offset
        let firstTag = data[pos]
        pos += 1

        let tagClass = (firstTag >> 6) & 0x03
        let isConstructed = (firstTag & 0x20) != 0
        let lowTag = firstTag & 0x1F
        var tagNumber = UInt32(lowTag)

        if lowTag == 0x1F {
            tagNumber = 0
            var tagBytes = 0
            while pos < end && tagBytes < 4 {
                let b = data[pos]
                pos += 1
                tagBytes += 1
                tagNumber = (tagNumber << 7) | UInt32(b & 0x7F)
                if (b & 0x80) == 0 {
                    break
                }
                if tagBytes == 4 {
                    return nil
                }
            }
        }

        guard pos < end else { return nil }
        let lenByte = data[pos]
        pos += 1

        let contentLength: Int
        if (lenByte & 0x80) == 0 {
            contentLength = Int(lenByte)
        } else {
            let numOctets = Int(lenByte & 0x7F)
            // Reject indefinite length (0) and oversized length fields (> 4 bytes)
            guard numOctets >= 1, numOctets <= 4, end - pos >= numOctets else { return nil }
            var lengthAcc: UInt64 = 0
            for _ in 0..<numOctets {
                lengthAcc = (lengthAcc << 8) | UInt64(data[pos])
                pos += 1
            }
            guard lengthAcc <= UInt64(end - pos) else { return nil }
            contentLength = Int(lengthAcc)
        }

        guard contentLength >= 0, end - pos >= contentLength else { return nil }
        let contentEnd = pos + contentLength
        return DERElement(
            tagClass: tagClass,
            isConstructed: isConstructed,
            tagNumber: tagNumber,
            contentRange: pos..<contentEnd,
            nextOffset: contentEnd
        )
    }

    private static func parseDERDictionary(_ data: Data, range: Range<Int>, depth: Int) -> [String: Any]? {
        guard depth <= maxDERDepth else { return nil }
        var result: [String: Any] = [:]
        var pos = range.lowerBound
        var count = 0

        while pos < range.upperBound && count < maxDERContainerItems {
            guard let item = readDERElement(data, at: pos, end: range.upperBound) else {
                return nil
            }
            pos = item.nextOffset
            count += 1

            // Each dictionary entry is a SEQUENCE { key: UTF8String, value: Any }
            guard item.tagClass == 0 && item.isConstructed && item.tagNumber == 16 else {
                return nil
            }
            guard let keyElem = readDERElement(data, at: item.contentRange.lowerBound, end: item.contentRange.upperBound),
                  !keyElem.isConstructed,
                  keyElem.tagClass == 0,
                  keyElem.tagNumber == 12 || keyElem.tagNumber == 19 || keyElem.tagNumber == 22,
                  let valElem = readDERElement(data, at: keyElem.nextOffset, end: item.contentRange.upperBound),
                  valElem.nextOffset == item.contentRange.upperBound else {
                return nil
            }
            let key = String(decoding: data[keyElem.contentRange], as: UTF8.self)
            result[key] = decodeDERValue(data, element: valElem, depth: depth + 1)
        }
        return result
    }

    private static func decodeDERValue(_ data: Data, element: DERElement, depth: Int) -> Any {
        guard depth <= maxDERDepth else {
            return Data(data[element.contentRange])
        }

        if element.tagClass == 0 {
            switch element.tagNumber {
            case 1 where !element.isConstructed: // BOOLEAN
                guard !element.contentRange.isEmpty else { return false }
                return data[element.contentRange.lowerBound] != 0

            case 2 where !element.isConstructed: // INTEGER
                return decodeDERInteger(data, range: element.contentRange)

            case 3 where !element.isConstructed: // BIT STRING
                if element.contentRange.count >= 1 {
                    let payloadStart = element.contentRange.lowerBound + 1
                    return Data(data[payloadStart..<element.contentRange.upperBound])
                }
                return Data()

            case 4 where !element.isConstructed: // OCTET STRING
                return Data(data[element.contentRange])

            case 5 where !element.isConstructed: // NULL (plist-safe empty string)
                return ""

            case 12, 19, 22: // UTF8String, PrintableString, IA5String
                return String(decoding: data[element.contentRange], as: UTF8.self)

            case 16 where element.isConstructed: // SEQUENCE -> Array
                return decodeDERArray(data, range: element.contentRange, depth: depth + 1)

            case 17 where element.isConstructed: // SET -> Dictionary if key-value pairs, else Array
                if !element.contentRange.isEmpty,
                   let dict = parseDERDictionary(data, range: element.contentRange, depth: depth + 1) {
                    return dict
                }
                return decodeDERArray(data, range: element.contentRange, depth: depth + 1)

            default:
                break
            }
        } else if element.tagClass == 2 && element.isConstructed {
            // Context-specific constructed (e.g. Apple CoreEntitlements 0xB0 nested dict)
            if let dict = parseDERDictionary(data, range: element.contentRange, depth: depth + 1) {
                return dict
            }
            return decodeDERArray(data, range: element.contentRange, depth: depth + 1)
        }

        if element.isConstructed {
            return decodeDERArray(data, range: element.contentRange, depth: depth + 1)
        }
        return Data(data[element.contentRange])
    }

    private static func decodeDERArray(_ data: Data, range: Range<Int>, depth: Int) -> [Any] {
        guard depth <= maxDERDepth else { return [] }
        var items: [Any] = []
        var pos = range.lowerBound
        var count = 0
        while pos < range.upperBound && count < maxDERContainerItems {
            guard let child = readDERElement(data, at: pos, end: range.upperBound) else { break }
            pos = child.nextOffset
            count += 1
            items.append(decodeDERValue(data, element: child, depth: depth + 1))
        }
        return items
    }

    private static func decodeDERInteger(_ data: Data, range: Range<Int>) -> Any {
        let len = range.count
        guard len > 0 else { return Int64(0) }
        let firstByte = data[range.lowerBound]
        if len <= 8 {
            let isNegative = (firstByte & 0x80) != 0
            var acc: UInt64 = isNegative ? UInt64.max : 0
            for idx in range {
                acc = (acc << 8) | UInt64(data[idx])
            }
            return Int64(bitPattern: acc)
        }
        if len == 9 && firstByte == 0x00 {
            var acc: UInt64 = 0
            for idx in (range.lowerBound + 1)..<range.upperBound {
                acc = (acc << 8) | UInt64(data[idx])
            }
            return acc
        }
        return Data(data[range])
    }
}
