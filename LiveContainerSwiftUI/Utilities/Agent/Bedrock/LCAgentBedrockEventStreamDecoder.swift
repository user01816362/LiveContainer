//
//  LCAgentBedrockEventStreamDecoder.swift
//  LiveContainerSwiftUI
//
//  AWS binary EventStream framing, incremental decoder, and IEEE CRC32 verification.
//

import Foundation

// MARK: - AWS Binary EventStream Errors, Frame & Incremental Decoder

enum LCAgentBedrockEventStreamError: LocalizedError, Equatable, Sendable {
    case invalidFrameLength(UInt32)
    case invalidHeadersLength(UInt32, totalLength: UInt32)
    case preludeCRCMismatch(expected: UInt32, actual: UInt32)
    case messageCRCMismatch(expected: UInt32, actual: UInt32)
    case malformedHeader(String)
    case unsupportedHeaderValueType(UInt8)
    case truncatedFrame(remainingBytes: Int)

    var errorDescription: String? {
        switch self {
        case .invalidFrameLength(let length):
            return "Invalid AWS EventStream frame length: \(length) bytes."
        case .invalidHeadersLength(let headersLength, let totalLength):
            return "Invalid AWS EventStream headers length (\(headersLength)) for frame length \(totalLength)."
        case .preludeCRCMismatch(let expected, let actual):
            return String(
                format: "AWS EventStream prelude CRC32 mismatch (expected 0x%08X, actual 0x%08X).",
                expected,
                actual
            )
        case .messageCRCMismatch(let expected, let actual):
            return String(
                format: "AWS EventStream message CRC32 mismatch (expected 0x%08X, actual 0x%08X).",
                expected,
                actual
            )
        case .malformedHeader(let detail):
            return "Malformed AWS EventStream header: \(detail)"
        case .unsupportedHeaderValueType(let rawType):
            return "Unsupported AWS EventStream header value type: \(rawType)."
        case .truncatedFrame(let remainingBytes):
            return "AWS EventStream ended with \(remainingBytes) trailing byte(s) of an incomplete frame."
        }
    }
}

struct LCAgentBedrockEventStreamFrame: Equatable, Sendable {
    let headers: [String: String]
    let payload: Data

    init(headers: [String: String], payload: Data) {
        self.headers = headers
        self.payload = payload
    }

    var messageType: String? { headers[":message-type"] }
    var eventType: String? { headers[":event-type"] }
    var exceptionType: String? { headers[":exception-type"] }
    var contentType: String? { headers[":content-type"] }
    var errorCode: String? { headers[":error-code"] }
    var errorMessage: String? { headers[":error-message"] }
}

/// Incremental, zero-dependency decoder for AWS Binary EventStream (`application/vnd.amazon.eventstream`).
/// Supports arbitrary chunk boundaries (including 1-byte increments) and verifies IEEE 802.3 CRC32
/// checksums on both the 8-byte prelude and the full message in pure Swift.
struct LCAgentBedrockEventStreamDecoder: Sendable {
    static let minimumFrameBytes: UInt32 = 16
    static let maximumFrameBytes: UInt32 = 16 * 1024 * 1024

    private struct ValidatedPrelude: Sendable {
        let totalLength: Int
        let headersLength: Int
    }

    private var buffer: [UInt8] = []
    private var readOffset: Int = 0
    private var validatedPrelude: ValidatedPrelude? = nil

    init() {}

    var bufferedByteCount: Int {
        buffer.count - readOffset
    }

    var hasIncompleteData: Bool {
        bufferedByteCount > 0
    }

    /// Appends a single byte and returns a decoded frame if one just completed.
    mutating func append(_ byte: UInt8) throws -> LCAgentBedrockEventStreamFrame? {
        buffer.append(byte)
        return try decodeNextFrame()
    }

    /// Appends a chunk of bytes and returns all complete frames decoded from the stream.
    mutating func append(_ chunk: Data) throws -> [LCAgentBedrockEventStreamFrame] {
        guard !chunk.isEmpty else { return [] }
        buffer.reserveCapacity(buffer.count + chunk.count)
        buffer.append(contentsOf: chunk)

        var frames: [LCAgentBedrockEventStreamFrame] = []
        while let frame = try decodeNextFrame() {
            frames.append(frame)
        }
        return frames
    }

    /// Validates that no partial frame bytes remain buffered at EOF.
    func finish() throws {
        let remaining = bufferedByteCount
        if remaining > 0 {
            throw LCAgentBedrockEventStreamError.truncatedFrame(remainingBytes: remaining)
        }
    }

    /// Computes standard IEEE 802.3 CRC32 (ISO 3309 / GZIP / zlib polynomial 0xEDB88320) over `data`.
    static func ieeeCRC32(_ data: Data) -> UInt32 {
        guard !data.isEmpty else { return 0 }
        return data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                return 0
            }
            return computeCRC32(base: base, count: rawBuffer.count)
        }
    }

    // MARK: Private Frame Parsing

    private static let crc32Table: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                if (c & 1) != 0 {
                    c = 0xEDB88320 ^ (c >> 1)
                } else {
                    c >>= 1
                }
            }
            table[i] = c
        }
        return table
    }()

    private static func ieeeCRC32(_ slice: ArraySlice<UInt8>) -> UInt32 {
        guard !slice.isEmpty else { return 0 }
        return slice.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return 0 }
            return computeCRC32(base: base, count: buf.count)
        }
    }

    private static func computeCRC32(base: UnsafePointer<UInt8>, count: Int) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        let table = crc32Table
        for i in 0..<count {
            let idx = Int((crc ^ UInt32(base[i])) & 0xFF)
            crc = table[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    private mutating func decodeNextFrame() throws -> LCAgentBedrockEventStreamFrame? {
        let available = buffer.count - readOffset

        if validatedPrelude == nil {
            guard available >= 12 else { return nil }

            let totalLength = readUInt32BE(at: readOffset)
            guard totalLength >= Self.minimumFrameBytes && totalLength <= Self.maximumFrameBytes else {
                throw LCAgentBedrockEventStreamError.invalidFrameLength(totalLength)
            }

            let headersLength = readUInt32BE(at: readOffset + 4)
            guard headersLength <= totalLength - Self.minimumFrameBytes else {
                throw LCAgentBedrockEventStreamError.invalidHeadersLength(
                    headersLength,
                    totalLength: totalLength
                )
            }

            let expectedPreludeCRC = readUInt32BE(at: readOffset + 8)
            let actualPreludeCRC = Self.ieeeCRC32(buffer[readOffset..<(readOffset + 8)])
            guard actualPreludeCRC == expectedPreludeCRC else {
                throw LCAgentBedrockEventStreamError.preludeCRCMismatch(
                    expected: expectedPreludeCRC,
                    actual: actualPreludeCRC
                )
            }

            validatedPrelude = ValidatedPrelude(
                totalLength: Int(totalLength),
                headersLength: Int(headersLength)
            )
        }

        guard let prelude = validatedPrelude, available >= prelude.totalLength else {
            return nil
        }

        let frameStart = readOffset
        let frameEnd = frameStart + prelude.totalLength
        let messageCRCStart = frameEnd - 4
        let expectedMessageCRC = readUInt32BE(at: messageCRCStart)
        let actualMessageCRC = Self.ieeeCRC32(buffer[frameStart..<messageCRCStart])

        validatedPrelude = nil

        guard actualMessageCRC == expectedMessageCRC else {
            throw LCAgentBedrockEventStreamError.messageCRCMismatch(
                expected: expectedMessageCRC,
                actual: actualMessageCRC
            )
        }

        let headersStart = frameStart + 12
        let headersEnd = headersStart + prelude.headersLength
        let headers = try parseHeaders(from: headersStart, to: headersEnd)
        let payload = Data(buffer[headersEnd..<messageCRCStart])

        readOffset = frameEnd
        compactBufferIfNeeded()

        return LCAgentBedrockEventStreamFrame(headers: headers, payload: payload)
    }

    private mutating func compactBufferIfNeeded() {
        if readOffset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= 4_096 && readOffset * 2 >= buffer.count {
            buffer.removeFirst(readOffset)
            readOffset = 0
        }
    }

    private func parseHeaders(from start: Int, to end: Int) throws -> [String: String] {
        var headers: [String: String] = [:]
        var cursor = start

        while cursor < end {
            let nameLength = Int(buffer[cursor])
            cursor += 1

            guard nameLength > 0, cursor + nameLength <= end else {
                throw LCAgentBedrockEventStreamError.malformedHeader(
                    "Header name length \(nameLength) out of bounds."
                )
            }

            guard let name = String(bytes: buffer[cursor..<(cursor + nameLength)], encoding: .utf8) else {
                throw LCAgentBedrockEventStreamError.malformedHeader("Header name is not valid UTF-8.")
            }
            cursor += nameLength

            guard cursor < end else {
                throw LCAgentBedrockEventStreamError.malformedHeader("Missing value type for header '\(name)'.")
            }

            let valueType = buffer[cursor]
            cursor += 1

            switch valueType {
            case 0: // Bool true (0 bytes)
                headers[name] = "true"

            case 1: // Bool false (0 bytes)
                headers[name] = "false"

            case 2: // Byte (1 byte)
                guard cursor + 1 <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated byte header '\(name)'.")
                }
                let value = Int8(bitPattern: buffer[cursor])
                cursor += 1
                headers[name] = String(value)

            case 3: // Short (2 bytes, big-endian)
                guard cursor + 2 <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated short header '\(name)'.")
                }
                let value = Int16(bitPattern: readUInt16BE(at: cursor))
                cursor += 2
                headers[name] = String(value)

            case 4: // Int (4 bytes, big-endian)
                guard cursor + 4 <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated int header '\(name)'.")
                }
                let value = Int32(bitPattern: readUInt32BE(at: cursor))
                cursor += 4
                headers[name] = String(value)

            case 5: // Long (8 bytes, big-endian)
                guard cursor + 8 <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated long header '\(name)'.")
                }
                let value = Int64(bitPattern: readUInt64BE(at: cursor))
                cursor += 8
                headers[name] = String(value)

            case 6: // Byte array (2-byte length + N bytes)
                guard cursor + 2 <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated bytes length for header '\(name)'.")
                }
                let byteLen = Int(readUInt16BE(at: cursor))
                cursor += 2
                guard cursor + byteLen <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated bytes payload for header '\(name)'.")
                }
                let bytesData = Data(buffer[cursor..<(cursor + byteLen)])
                cursor += byteLen
                headers[name] = bytesData.base64EncodedString()

            case 7: // UTF-8 String (2-byte length + N bytes)
                guard cursor + 2 <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated string length for header '\(name)'.")
                }
                let stringLen = Int(readUInt16BE(at: cursor))
                cursor += 2
                guard cursor + stringLen <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated string payload for header '\(name)'.")
                }
                guard let value = String(bytes: buffer[cursor..<(cursor + stringLen)], encoding: .utf8) else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Header '\(name)' string is not valid UTF-8.")
                }
                cursor += stringLen
                headers[name] = value

            case 8: // Timestamp (8 bytes, big-endian epoch milliseconds)
                guard cursor + 8 <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated timestamp header '\(name)'.")
                }
                let epochMillis = Int64(bitPattern: readUInt64BE(at: cursor))
                cursor += 8
                headers[name] = String(epochMillis)

            case 9: // UUID (16 bytes)
                guard cursor + 16 <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated UUID header '\(name)'.")
                }
                let uuid = formatUUID(at: cursor)
                cursor += 16
                headers[name] = uuid

            default:
                throw LCAgentBedrockEventStreamError.unsupportedHeaderValueType(valueType)
            }
        }

        return headers
    }

    private func readUInt16BE(at index: Int) -> UInt16 {
        (UInt16(buffer[index]) << 8) | UInt16(buffer[index + 1])
    }

    private func readUInt32BE(at index: Int) -> UInt32 {
        (UInt32(buffer[index]) << 24)
            | (UInt32(buffer[index + 1]) << 16)
            | (UInt32(buffer[index + 2]) << 8)
            | UInt32(buffer[index + 3])
    }

    private func readUInt64BE(at index: Int) -> UInt64 {
        (UInt64(readUInt32BE(at: index)) << 32) | UInt64(readUInt32BE(at: index + 4))
    }

    private func formatUUID(at index: Int) -> String {
        let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
        var chars: [UInt8] = []
        chars.reserveCapacity(36)
        for offset in 0..<16 {
            if offset == 4 || offset == 6 || offset == 8 || offset == 10 {
                chars.append(0x2D) // '-'
            }
            let byte = buffer[index + offset]
            chars.append(hexDigits[Int(byte >> 4)])
            chars.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: chars, as: UTF8.self)
    }
}
