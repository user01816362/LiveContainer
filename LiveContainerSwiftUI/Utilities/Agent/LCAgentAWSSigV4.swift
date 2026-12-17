//
//  LCAgentAWSSigV4.swift
//  LiveContainerSwiftUI
//
//  Pure-Swift CryptoKit AWS Signature Version 4 (SigV4) request signer
//  with AWS Bedrock double-URI-encoding and canonical query string sorting.
//

import Foundation
import CryptoKit

struct LCAgentAWSCredentials: Equatable, Sendable {
    let accessKeyID: String
    let secretAccessKey: String
    let sessionToken: String?

    init(
        accessKeyID: String,
        secretAccessKey: String,
        sessionToken: String? = nil
    ) {
        self.accessKeyID = accessKeyID
        self.secretAccessKey = secretAccessKey
        self.sessionToken = sessionToken
    }
}

enum LCAgentAWSSigV4 {
    private static let uppercaseHexDigits: [UInt8] = Array("0123456789ABCDEF".utf8)
    private static let lowercaseHexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    /// Strict RFC 3986 URI encoding required by AWS SigV4.
    /// Keeps unreserved bytes (`A-Z`, `a-z`, `0-9`, `-`, `_`, `.`, `~`) unencoded
    /// (and `/` when `encodeSlash == false`); encodes all other UTF-8 bytes as uppercase `%XX`.
    static func awsURIEncode(_ value: String, encodeSlash: Bool = true) -> String {
        var encodedBytes: [UInt8] = []
        encodedBytes.reserveCapacity(value.utf8.count)

        for byte in value.utf8 {
            let isUnreserved =
                (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A) // a-z
                || (byte >= 0x30 && byte <= 0x39) // 0-9
                || byte == 0x2D // -
                || byte == 0x5F // _
                || byte == 0x2E // .
                || byte == 0x7E // ~
                || (!encodeSlash && byte == 0x2F) // /

            if isUnreserved {
                encodedBytes.append(byte)
            } else {
                encodedBytes.append(0x25) // %
                encodedBytes.append(uppercaseHexDigits[Int(byte >> 4)])
                encodedBytes.append(uppercaseHexDigits[Int(byte & 0x0F)])
            }
        }

        return String(decoding: encodedBytes, as: UTF8.self)
    }

    /// Computes AWS SigV4 `CanonicalURI` from a wire-percent-encoded path using AWS's
    /// double-URI-encoding rule (`useDoubleURIEncode = true`, required for `bedrock`):
    /// normalizes leading `/` (empty -> `/`), splits by `/`, URI-encodes each segment
    /// (so `%3A` on the wire becomes `%253A` and `%2F` becomes `%252F`), and rejoins with `/`.
    static func canonicalURI(fromWirePercentEncodedPath wirePath: String) -> String {
        guard !wirePath.isEmpty else { return "/" }
        let normalized = wirePath.hasPrefix("/") ? wirePath : "/" + wirePath
        let segments = normalized.split(separator: "/", omittingEmptySubsequences: false)
        return segments
            .map { awsURIEncode(String($0), encodeSlash: true) }
            .joined(separator: "/")
    }

    /// Computes the AWS SigV4 `CanonicalQueryString` from `url`:
    /// URI-encodes both name and value with `awsURIEncode(..., encodeSlash: true)`,
    /// sorts lexicographically by `(encodedName, encodedValue)`, and joins with `&`.
    static func canonicalQueryString(from url: URL) -> String {
        guard let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              !queryItems.isEmpty else {
            return ""
        }

        let encodedPairs: [(String, String)] = queryItems.map { item in
            (
                awsURIEncode(item.name, encodeSlash: true),
                awsURIEncode(item.value ?? "", encodeSlash: true)
            )
        }

        let sorted = encodedPairs.sorted { lhs, rhs in
            if lhs.0 != rhs.0 {
                return lhs.0.utf8.lexicographicallyPrecedes(rhs.0.utf8)
            }
            return lhs.1.utf8.lexicographicallyPrecedes(rhs.1.utf8)
        }

        return sorted.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
    }

    /// Returns the lowercase hexadecimal SHA-256 digest of `data`.
    static func sha256Hex(_ data: Data) -> String {
        hexEncodeLowercase(SHA256.hash(data: data))
    }

    /// Signs `request` in-place using AWS Signature Version 4 (`AWS4-HMAC-SHA256`).
    static func sign(
        request: inout URLRequest,
        wirePercentEncodedPath: String,
        body: Data,
        region: String,
        service: String = "bedrock",
        credentials: LCAgentAWSCredentials,
        date: Date = Date()
    ) throws {
        let accessKeyID = credentials.accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secretAccessKey = credentials.secretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !accessKeyID.isEmpty, !secretAccessKey.isEmpty else {
            throw LCAgentError.missingAPIKey(.awsBedrock)
        }

        let normalizedRegion = region.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedService = service.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedRegion.isEmpty else {
            throw LCAgentError.invalidEndpointURL("AWS region cannot be empty.")
        }
        guard !normalizedService.isEmpty else {
            throw LCAgentError.invalidEndpointURL("AWS service cannot be empty.")
        }

        guard let url = request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let rawHost = components.host,
              !rawHost.isEmpty else {
            throw LCAgentError.invalidEndpointURL("Cannot sign AWS request without a valid URL host.")
        }

        let hostHeader = formattedHostHeader(
            rawHost: rawHost,
            scheme: components.scheme?.lowercased(),
            port: components.port
        )

        let (amzDate, dateStamp) = formatAWSDates(date)
        let payloadHash = sha256Hex(body)
        let trimmedSessionToken = credentials.sessionToken?.trimmingCharacters(in: .whitespacesAndNewlines)

        request.setValue(hostHeader, forHTTPHeaderField: "Host")
        request.setValue(amzDate, forHTTPHeaderField: "X-Amz-Date")
        request.setValue(payloadHash, forHTTPHeaderField: "X-Amz-Content-Sha256")
        if let token = trimmedSessionToken, !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "X-Amz-Security-Token")
        } else {
            request.setValue(nil, forHTTPHeaderField: "X-Amz-Security-Token")
        }

        var headersToSign: [(String, String)] = [
            ("host", normalizeHeaderValue(hostHeader)),
            ("x-amz-content-sha256", payloadHash),
            ("x-amz-date", amzDate)
        ]
        if let token = trimmedSessionToken, !token.isEmpty {
            headersToSign.append(("x-amz-security-token", normalizeHeaderValue(token)))
        }
        headersToSign.sort { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }

        let canonicalHeaders = headersToSign.map { "\($0.0):\($0.1)\n" }.joined()
        let signedHeaders = headersToSign.map(\.0).joined(separator: ";")

        let method = (request.httpMethod ?? "GET")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        let resolvedCanonicalURI = canonicalURI(fromWirePercentEncodedPath: wirePercentEncodedPath)
        let resolvedCanonicalQuery = canonicalQueryString(from: url)

        let canonicalRequest = [
            method,
            resolvedCanonicalURI,
            resolvedCanonicalQuery,
            canonicalHeaders,
            signedHeaders,
            payloadHash
        ].joined(separator: "\n")

        let credentialScope = "\(dateStamp)/\(normalizedRegion)/\(normalizedService)/aws4_request"
        let canonicalRequestHash = sha256Hex(Data(canonicalRequest.utf8))
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            credentialScope,
            canonicalRequestHash
        ].joined(separator: "\n")

        let kDate = hmacSHA256(key: Data(("AWS4" + secretAccessKey).utf8), message: Data(dateStamp.utf8))
        let kRegion = hmacSHA256(key: kDate, message: Data(normalizedRegion.utf8))
        let kService = hmacSHA256(key: kRegion, message: Data(normalizedService.utf8))
        let kSigning = hmacSHA256(key: kService, message: Data("aws4_request".utf8))
        let signatureBytes = hmacSHA256(key: kSigning, message: Data(stringToSign.utf8))
        let signature = hexEncodeLowercase(signatureBytes)

        let authorization = "AWS4-HMAC-SHA256 Credential=\(accessKeyID)/\(credentialScope), SignedHeaders=\(signedHeaders), Signature=\(signature)"
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
    }

    // MARK: - Private Helpers

    private static func formattedHostHeader(rawHost: String, scheme: String?, port: Int?) -> String {
        let lowerHost = rawHost.lowercased()
        let bracketedHost: String
        if lowerHost.contains(":") && !lowerHost.hasPrefix("[") {
            bracketedHost = "[\(lowerHost)]"
        } else {
            bracketedHost = lowerHost
        }

        guard let port else {
            return bracketedHost
        }
        if (scheme == "https" && port == 443) || (scheme == "http" && port == 80) {
            return bracketedHost
        }
        return "\(bracketedHost):\(port)"
    }

    private static func formatAWSDates(_ date: Date) -> (amzDate: String, dateStamp: String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)

        let year = components.year ?? 1970
        let month = components.month ?? 1
        let day = components.day ?? 1
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0
        let second = components.second ?? 0

        let dateStamp = "\(pad4(year))\(pad2(month))\(pad2(day))"
        let amzDate = "\(dateStamp)T\(pad2(hour))\(pad2(minute))\(pad2(second))Z"
        return (amzDate: amzDate, dateStamp: dateStamp)
    }

    private static func pad2(_ value: Int) -> String {
        value < 10 ? "0\(value)" : "\(value)"
    }

    private static func pad4(_ value: Int) -> String {
        if value < 10 { return "000\(value)" }
        if value < 100 { return "00\(value)" }
        if value < 1000 { return "0\(value)" }
        return "\(value)"
    }

    private static func normalizeHeaderValue(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = ""
        result.reserveCapacity(trimmed.count)
        var previousWasSpace = false
        for character in trimmed {
            if character == " " || character == "\t" {
                if !previousWasSpace {
                    result.append(" ")
                    previousWasSpace = true
                }
            } else {
                result.append(character)
                previousWasSpace = false
            }
        }
        return result
    }

    private static func hmacSHA256(key: Data, message: Data) -> Data {
        let symmetricKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: symmetricKey)
        return Data(mac)
    }

    private static func hexEncodeLowercase<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var output: [UInt8] = []
        output.reserveCapacity(64)
        for byte in bytes {
            output.append(lowercaseHexDigits[Int(byte >> 4)])
            output.append(lowercaseHexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: output, as: UTF8.self)
    }
}
