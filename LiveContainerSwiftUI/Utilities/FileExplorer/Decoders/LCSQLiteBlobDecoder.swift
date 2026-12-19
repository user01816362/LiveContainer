//
//  LCSQLiteBlobDecoder.swift
//  LiveContainerSwiftUI
//
//  Forensic SQLite BLOB preview decoder supporting binary plists (with
//  NSKeyedArchiver unwrapping), JSON, UTF-8 text, image/PDF magic headers,
//  Gzip/Zlib decompression via Apple's Compression framework, protobuf wire
//  heuristics, and hex prefix fallback.
//

import Compression
import CoreFoundation
import Foundation

/// Formats raw SQLite BLOB column bytes into concise, human-readable previews.
enum LCSQLiteBlobDecoder {
    private static let maxStructuredDecodeBytes = 512 * 1024
    private static let maxDecompressedPreviewBytes = 1024

    /// Decodes a SQLite BLOB into a compact single-line preview string.
    static func formatBlobPreview(
        _ data: Data,
        totalByteCount: Int? = nil,
        maxPreviewLength: Int = 240
    ) -> String {
        let reportedSize = totalByteCount ?? data.count
        guard !data.isEmpty else { return "<BLOB \(reportedSize) B>" }
        return decode(data, reportedSize: reportedSize, maxPreviewLength: maxPreviewLength, allowDecompress: true)
    }

    private static func decode(
        _ data: Data,
        reportedSize: Int,
        maxPreviewLength: Int,
        allowDecompress: Bool
    ) -> String {
        let limit = max(32, maxPreviewLength)

        if data.count >= 8, data.starts(with: Data("bplist00".utf8)),
           data.count == reportedSize, data.count <= maxStructuredDecodeBytes,
           let plistSummary = decodeBinaryPlist(data, maxLength: limit) {
            return plistSummary
        }
        if let mediaSummary = detectMediaHeader(data, reportedSize: reportedSize) {
            return mediaSummary
        }
        if allowDecompress, let compressed = decodeCompressed(data, reportedSize: reportedSize, maxLength: limit) {
            return compressed
        }
        if data.count == reportedSize, data.count <= maxStructuredDecodeBytes,
           let jsonSummary = decodeJSON(data, maxLength: limit) {
            return jsonSummary
        }
        if let textSummary = decodePrintableUTF8(data, reportedSize: reportedSize, maxLength: limit) {
            return textSummary
        }
        if let protoSummary = decodeProtobufHeuristic(data, reportedSize: reportedSize, maxLength: limit) {
            return protoSummary
        }
        let hex = data.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
        return "<BLOB \(reportedSize) B: \(hex)\(reportedSize > 16 ? " …" : "")>"
    }

    // MARK: - Binary Plist / NSKeyedArchiver

    private static func decodeBinaryPlist(_ data: Data, maxLength: Int) -> String? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else {
            return nil
        }
        let isArchive = LCKeyedArchiverDecoder.isKeyedArchive(plist)
        let unwrapped = isArchive ? LCKeyedArchiverDecoder.unwrap(plist, maxDepth: 8) : plist
        let prefix = isArchive ? "NSKeyedArchiver: " : "bplist: "
        let sanitized = jsonSafeValue(unwrapped, depth: 0)
        let rendered: String
        if JSONSerialization.isValidJSONObject(sanitized),
           let jsonData = try? JSONSerialization.data(withJSONObject: sanitized, options: [.sortedKeys]),
           let jsonStr = String(data: jsonData, encoding: .utf8) {
            rendered = jsonStr
        } else {
            rendered = String(describing: sanitized)
        }
        return truncate(prefix + rendered, maxLength: maxLength)
    }

    private static func jsonSafeValue(_ value: Any, depth: Int) -> Any {
        guard depth < 6 else { return "…" }
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for key in dict.keys.sorted().prefix(24) { out[key] = jsonSafeValue(dict[key] as Any, depth: depth + 1) }
            if dict.count > 24 { out["…"] = "+\(dict.count - 24) keys" }
            return out
        }
        if let array = value as? [Any] {
            var out = array.prefix(16).map { jsonSafeValue($0, depth: depth + 1) }
            if array.count > 16 { out.append("…+\(array.count - 16)") }
            return out
        }
        if let str = value as? String { return str.count > 120 ? String(str.prefix(120)) + "…" : str }
        if let date = value as? Date { return ISO8601DateFormatter().string(from: date) }
        if let data = value as? Data { return "<Data \(data.count) B>" }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return num.boolValue }
            let d = num.doubleValue
            return (d.isNaN || d.isInfinite) ? String(d) : num
        }
        return String(describing: value)
    }

    // MARK: - Media & PDF Magic

    private static func detectMediaHeader(_ data: Data, reportedSize: Int) -> String? {
        if data.count >= 8, data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            if let w = data.lcReadUInt32(at: 16).map(UInt32.init(bigEndian:)),
               let h = data.lcReadUInt32(at: 20).map(UInt32.init(bigEndian:)), w > 0, h > 0 {
                return "<PNG \(w)x\(h) / \(reportedSize) B>"
            }
            return "<PNG / \(reportedSize) B>"
        }
        if data.count >= 3, data[data.startIndex] == 0xFF, data[data.startIndex + 1] == 0xD8, data[data.startIndex + 2] == 0xFF {
            if let (w, h) = parseJPEGDimensions(data) { return "<JPEG \(w)x\(h) / \(reportedSize) B>" }
            return "<JPEG / \(reportedSize) B>"
        }
        if data.count >= 10, data.starts(with: Data("GIF87a".utf8)) || data.starts(with: Data("GIF89a".utf8)) {
            if let w = data.lcReadUInt16(at: 6).map(UInt16.init(littleEndian:)),
               let h = data.lcReadUInt16(at: 8).map(UInt16.init(littleEndian:)) {
                return "<GIF \(w)x\(h) / \(reportedSize) B>"
            }
            return "<GIF / \(reportedSize) B>"
        }
        if data.count >= 12, data.starts(with: Data("RIFF".utf8)),
           data[data.startIndex + 8 ..< data.startIndex + 12] == Data("WEBP".utf8) {
            if let (w, h) = parseWebPDimensions(data) { return "<WEBP \(w)x\(h) / \(reportedSize) B>" }
            return "<WEBP / \(reportedSize) B>"
        }
        if data.count >= 12, data[data.startIndex + 4 ..< data.startIndex + 8] == Data("ftyp".utf8) {
            let brand = String(decoding: data[data.startIndex + 8 ..< data.startIndex + 12], as: UTF8.self)
            if ["heic", "heix", "hevc", "hevx", "mif1", "msf1"].contains(brand) {
                return "<HEIC (\(brand)) / \(reportedSize) B>"
            }
        }
        if data.count >= 5, data.starts(with: Data("%PDF-".utf8)) {
            let ver = String(decoding: data.prefix(10), as: UTF8.self)
                .replacingOccurrences(of: "%PDF-", with: "")
                .prefix { $0.isNumber || $0 == "." }
            return ver.isEmpty ? "<PDF / \(reportedSize) B>" : "<PDF \(ver) / \(reportedSize) B>"
        }
        return nil
    }

    private static func parseJPEGDimensions(_ data: Data) -> (Int, Int)? {
        let limit = min(data.count, 65_536)
        var i = 2
        while i + 9 <= limit {
            guard data[data.startIndex + i] == 0xFF else { i += 1; continue }
            var mIdx = i + 1
            while mIdx < limit && data[data.startIndex + mIdx] == 0xFF { mIdx += 1 }
            guard mIdx < limit else { break }
            let marker = data[data.startIndex + mIdx]
            i = mIdx + 1
            if marker == 0xD9 || marker == 0xDA { break }
            if marker == 0x01 || (0xD0...0xD8).contains(marker) { continue }
            guard let segLen = data.lcReadUInt16(at: i).map(UInt16.init(bigEndian:)), segLen >= 2 else { break }
            if (0xC0...0xC2).contains(marker),
               let h = data.lcReadUInt16(at: i + 3).map(UInt16.init(bigEndian:)),
               let w = data.lcReadUInt16(at: i + 5).map(UInt16.init(bigEndian:)), w > 0, h > 0 {
                return (Int(w), Int(h))
            }
            i += Int(segLen)
        }
        return nil
    }

    private static func parseWebPDimensions(_ data: Data) -> (Int, Int)? {
        guard data.count >= 30 else { return nil }
        let chunk = String(decoding: data[data.startIndex + 12 ..< data.startIndex + 16], as: UTF8.self)
        if chunk == "VP8X" {
            let b = data.startIndex + 24
            let w = 1 + (Int(data[b]) | (Int(data[b + 1]) << 8) | (Int(data[b + 2]) << 16))
            let h = 1 + (Int(data[b + 3]) | (Int(data[b + 4]) << 8) | (Int(data[b + 5]) << 16))
            return (w, h)
        }
        if chunk == "VP8 ", data[data.startIndex + 23] == 0x9D, data[data.startIndex + 24] == 0x01, data[data.startIndex + 25] == 0x2A,
           let w = data.lcReadUInt16(at: 26).map(UInt16.init(littleEndian:)),
           let h = data.lcReadUInt16(at: 28).map(UInt16.init(littleEndian:)) {
            return (Int(w & 0x3FFF), Int(h & 0x3FFF))
        }
        return nil
    }

    // MARK: - Gzip / Zlib Decompression

    private static func decodeCompressed(_ data: Data, reportedSize: Int, maxLength: Int) -> String? {
        guard data.count >= 4 else { return nil }
        let b0 = data[data.startIndex]
        let b1 = data[data.startIndex + 1]

        if b0 == 0x1F, b1 == 0x8B, data[data.startIndex + 2] == 0x08 {
            guard let (payloadOff, filename) = parseGzipHeader(data) else { return "<Gzip / \(reportedSize) B>" }
            let nameTag = filename.map { " '\($0)'" } ?? ""
            let payload = data[data.startIndex + payloadOff ..< data.endIndex]
            if let inflated = inflatePrefix(payload, maxOutput: maxDecompressedPreviewBytes), !inflated.isEmpty {
                let inner = decode(inflated, reportedSize: inflated.count, maxPreviewLength: maxLength - 28, allowDecompress: false)
                return truncate("Gzip\(nameTag) (\(reportedSize) B) -> \(inner)", maxLength: maxLength)
            }
            return "<Gzip\(nameTag) / \(reportedSize) B>"
        }

        if b0 == 0x78, [0x01, 0x5E, 0x9C, 0xDA].contains(b1), ((Int(b0) << 8) | Int(b1)) % 31 == 0 {
            let headerLen = (b1 & 0x20) != 0 ? 6 : 2
            guard data.count > headerLen else { return "<Zlib / \(reportedSize) B>" }
            let payload = data[data.startIndex + headerLen ..< data.endIndex]
            if let inflated = inflatePrefix(payload, maxOutput: maxDecompressedPreviewBytes), !inflated.isEmpty {
                let inner = decode(inflated, reportedSize: inflated.count, maxPreviewLength: maxLength - 28, allowDecompress: false)
                return truncate("Zlib (\(reportedSize) B) -> \(inner)", maxLength: maxLength)
            }
            return "<Zlib / \(reportedSize) B>"
        }
        return nil
    }

    private static func parseGzipHeader(_ data: Data) -> (Int, String?)? {
        guard data.count >= 10 else { return nil }
        let flg = data[data.startIndex + 3]
        var offset = 10
        if (flg & 0x04) != 0 {
            guard let xlen = data.lcReadUInt16(at: offset).map(UInt16.init(littleEndian:)) else { return nil }
            offset += 2 + Int(xlen)
        }
        var filename: String?
        if (flg & 0x08) != 0 {
            guard offset < data.count else { return nil }
            let name = data.lcReadCString(at: offset, maxLength: 128)
            if !name.isEmpty { filename = name }
            guard let nul = data[data.startIndex + offset ..< data.endIndex].firstIndex(of: 0) else { return nil }
            offset = nul - data.startIndex + 1
        }
        if (flg & 0x10) != 0 {
            guard offset < data.count,
                  let nul = data[data.startIndex + offset ..< data.endIndex].firstIndex(of: 0) else { return nil }
            offset = nul - data.startIndex + 1
        }
        if (flg & 0x02) != 0 { offset += 2 }
        return offset < data.count ? (offset, filename) : nil
    }

    private static func inflatePrefix(_ deflateSlice: Data, maxOutput: Int) -> Data? {
        guard !deflateSlice.isEmpty, maxOutput > 0 else { return nil }
        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }
        guard compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) != COMPRESSION_STATUS_ERROR else {
            return nil
        }
        defer { compression_stream_destroy(streamPtr) }

        var output = Data(count: maxOutput)
        var written = 0
        let status: compression_status = deflateSlice.withUnsafeBytes { srcBuf in
            output.withUnsafeMutableBytes { dstBuf in
                guard let src = srcBuf.bindMemory(to: UInt8.self).baseAddress,
                      let dst = dstBuf.bindMemory(to: UInt8.self).baseAddress else { return COMPRESSION_STATUS_ERROR }
                streamPtr.pointee.src_ptr = src
                streamPtr.pointee.src_size = srcBuf.count
                streamPtr.pointee.dst_ptr = dst
                streamPtr.pointee.dst_size = dstBuf.count
                let rc = compression_stream_process(streamPtr, 0)
                written = dstBuf.count - streamPtr.pointee.dst_size
                return rc
            }
        }
        guard status != COMPRESSION_STATUS_ERROR, written > 0 else { return nil }
        return Data(output.prefix(written))
    }

    // MARK: - JSON, UTF-8, & Protobuf Heuristic

    private static func decodeJSON(_ data: Data, maxLength: Int) -> String? {
        guard let first = data.first(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }),
              first == 0x7B || first == 0x5B,
              let obj = try? JSONSerialization.jsonObject(with: data, options: []),
              let compact = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let text = String(data: compact, encoding: .utf8) else { return nil }
        return truncate("JSON: " + text, maxLength: maxLength)
    }

    private static func decodePrintableUTF8(_ data: Data, reportedSize: Int, maxLength: Int) -> String? {
        let sample = data.prefix(4096)
        guard !sample.contains(0), let text = String(data: sample, encoding: .utf8), !text.isEmpty else { return nil }
        var printable = 0
        var total = 0
        for s in text.unicodeScalars {
            total += 1
            if (s.value >= 0x20 && s.value != 0x7F) || s.value == 0x09 || s.value == 0x0A || s.value == 0x0D {
                printable += 1
            }
        }
        guard total > 0, printable * 10 >= total * 9 else { return nil }
        let collapsed = text.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        let suffix = data.count < reportedSize ? " (\(reportedSize) B)" : ""
        return truncate("UTF-8: \"\(collapsed)\"\(suffix)", maxLength: maxLength)
    }

    private static func decodeProtobufHeuristic(_ data: Data, reportedSize: Int, maxLength: Int) -> String? {
        let scanLimit = min(data.count, 4096)
        var offset = 0
        var fields: [String] = []
        var fieldCount = 0

        while offset < scanLimit && fieldCount < 16 {
            guard let (tag, nextOff) = readVarint(data, offset: offset, limit: scanLimit) else { return nil }
            let wireType = tag & 0x7
            let fieldNum = tag >> 3
            guard (1...100_000).contains(fieldNum) else { return nil }
            offset = nextOff

            switch wireType {
            case 0:
                guard let (val, after) = readVarint(data, offset: offset, limit: scanLimit) else { return nil }
                offset = after
                if fields.count < 8 { fields.append("#\(fieldNum)=\(val)") }
            case 1:
                guard offset + 8 <= scanLimit else { return nil }
                let val = data.lcReadUInt64(at: offset).map(UInt64.init(littleEndian:)) ?? 0
                offset += 8
                if fields.count < 8 { fields.append("#\(fieldNum)=0x\(String(val, radix: 16))") }
            case 2:
                guard let (len, afterLen) = readVarint(data, offset: offset, limit: scanLimit),
                      len <= UInt64(data.count), afterLen + Int(len) <= data.count else { return nil }
                let intLen = Int(len)
                if fields.count < 8 {
                    if intLen > 0, afterLen + intLen <= scanLimit {
                        let slice = data[data.startIndex + afterLen ..< data.startIndex + afterLen + intLen]
                        if !slice.contains(0), let s = String(data: slice, encoding: .utf8),
                           s.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) {
                            fields.append("#\(fieldNum)=\"\(truncate(s, maxLength: 32))\"")
                        } else {
                            fields.append("#\(fieldNum)=<\(intLen) B>")
                        }
                    } else {
                        fields.append("#\(fieldNum)=<\(intLen) B>")
                    }
                }
                offset = afterLen + intLen
            case 5:
                guard offset + 4 <= scanLimit else { return nil }
                let val = data.lcReadUInt32(at: offset).map(UInt32.init(littleEndian:)) ?? 0
                offset += 4
                if fields.count < 8 { fields.append("#\(fieldNum)=\(val)") }
            default:
                return nil
            }
            fieldCount += 1
        }

        guard (offset == data.count && fieldCount >= 1) || fieldCount >= 2 else { return nil }
        let more = offset < data.count ? ", …" : ""
        return truncate("Protobuf (\(reportedSize) B): \(fields.joined(separator: ", "))\(more)", maxLength: maxLength)
    }

    private static func readVarint(_ data: Data, offset: Int, limit: Int) -> (UInt64, Int)? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var idx = offset
        while idx < limit && shift < 64 {
            let byte = data[data.startIndex + idx]
            idx += 1
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 { return (result, idx) }
            shift += 7
        }
        return nil
    }

    private static func truncate(_ text: String, maxLength: Int) -> String {
        text.count > maxLength ? String(text.prefix(max(1, maxLength - 1))) + "…" : text
    }
}
