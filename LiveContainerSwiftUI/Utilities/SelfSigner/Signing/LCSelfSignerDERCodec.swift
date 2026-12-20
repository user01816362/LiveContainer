//
//  LCSelfSignerDERCodec.swift
//  LiveContainerSwiftUI
//
//  Minimal strict DER encoder, Apple CoreEntitlements Slot 7 DER encoder,
//  and X.509 / CMS BER/DER reader.
//

import Foundation
import Security

// MARK: - Minimal Strict DER Encoder & X.509 Parser

internal enum DERCodec {
    struct TLV {
        let tag: UInt8
        let raw: Data
        let content: Data
    }

    struct CertInfo {
        let serialRaw: Data
        let serialContent: Data
        let issuerRaw: Data
        let subjectRaw: Data
        let commonName: String?
    }

    static func lengthBytes(_ length: Int) -> Data {
        if length < 0x80 {
            return Data([UInt8(length)])
        }
        var value = length
        var bytes: [UInt8] = []
        while value > 0 {
            bytes.append(UInt8(value & 0xFF))
            value >>= 8
        }
        bytes.reverse()
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data(capacity: 1 + 5 + content.count)
        out.append(tag)
        out.append(lengthBytes(content.count))
        out.append(content)
        return out
    }

    static func sequence(_ parts: [Data]) -> Data {
        let joined = parts.reduce(into: Data()) { $0.append($1) }
        return tlv(0x30, joined)
    }

    static func setOf(_ parts: [Data]) -> Data {
        let joined = parts.reduce(into: Data()) { $0.append($1) }
        return tlv(0x31, joined)
    }

    static func contextConstructed(_ tagNumber: UInt8, _ content: Data) -> Data {
        tlv(0xA0 | tagNumber, content)
    }

    static func integer(_ value: Int64) -> Data {
        guard value >= 0 else {
            return tlv(0x02, Data([0x00]))
        }
        var v = UInt64(value)
        var bytes: [UInt8] = []
        if v == 0 {
            bytes = [0x00]
        } else {
            while v > 0 {
                bytes.append(UInt8(v & 0xFF))
                v >>= 8
            }
            bytes.reverse()
            if let first = bytes.first, (first & 0x80) != 0 {
                bytes.insert(0x00, at: 0)
            }
        }
        return tlv(0x02, Data(bytes))
    }

    static func oid(_ dotted: String) -> Data {
        let comps = dotted.split(separator: ".").compactMap { UInt64($0) }
        guard comps.count >= 2 else { return tlv(0x06, Data()) }
        var body = Data([UInt8(comps[0] * 40 + comps[1])])
        for comp in comps.dropFirst(2) {
            var v = comp
            var chunk: [UInt8] = [UInt8(v & 0x7F)]
            v >>= 7
            while v > 0 {
                chunk.append(0x80 | UInt8(v & 0x7F))
                v >>= 7
            }
            chunk.reverse()
            body.append(contentsOf: chunk)
        }
        return tlv(0x06, body)
    }

    static func null() -> Data {
        Data([0x05, 0x00])
    }

    static func utf8String(_ string: String) -> Data {
        tlv(0x0C, Data(string.utf8))
    }

    static func octetString(_ data: Data) -> Data {
        tlv(0x04, data)
    }

    static func utcTime(_ date: Date) -> Data {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let yr = (c.year ?? 2026) % 100
        let formatted = String(
            format: "%02d%02d%02d%02d%02d%02dZ",
            yr,
            c.month ?? 1,
            c.day ?? 1,
            c.hour ?? 0,
            c.minute ?? 0,
            c.second ?? 0
        )
        return tlv(0x17, Data(formatted.utf8))
    }

    static func algorithmIdentifier(_ oidString: String) -> Data {
        sequence([oid(oidString), null()])
    }

    static func attribute(_ oidString: String, values: [Data]) -> Data {
        sequence([oid(oidString), setOf(values)])
    }

    // MARK: - Apple CoreEntitlements Slot 7 DER (`0x70` APPLICATION 16 / `0xB0` CONTEXT 16)

    static func encodeCoreEntitlements(_ dict: [String: Any]) throws -> Data {
        let entries = try encodeCoreEntries(dict)
        return tlv(0x70, integer(1) + tlv(0xB0, entries))
    }

    private static func encodeCoreEntries(_ dict: [String: Any]) throws -> Data {
        let sortedKeys = dict.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        var out = Data()
        for key in sortedKeys {
            guard let val = dict[key] else { continue }
            let encodedVal = try encodeCoreValue(val)
            out.append(sequence([utf8String(key), encodedVal]))
        }
        return out
    }

    private static func encodeCoreValue(_ value: Any) throws -> Data {
        let obj: AnyObject = value as AnyObject
        if CFGetTypeID(obj) == CFBooleanGetTypeID() {
            let b = (value as? Bool) ?? false
            return tlv(0x01, Data([b ? 0xFF : 0x00]))
        }
        if let str = value as? String {
            return utf8String(str)
        }
        if let num = value as? NSNumber {
            let intVal = num.int64Value
            guard intVal >= 0 else {
                throw LCSelfSignerError.signingFailed("Negative integer entitlement values are not supported in DER encoding.")
            }
            return integer(intVal)
        }
        if let data = value as? Data {
            return octetString(data)
        }
        if let array = value as? [Any] {
            var items = Data()
            for element in array {
                items.append(try encodeCoreValue(element))
            }
            return tlv(0x30, items)
        }
        if let dict = value as? [String: Any] {
            return tlv(0xB0, try encodeCoreEntries(dict))
        }
        throw LCSelfSignerError.signingFailed("Unsupported entitlement value type '\(type(of: value))' for CoreEntitlements DER.")
    }

    // MARK: - Minimal X.509 & CMS BER/DER Reader

    static func parseCertificateInfo(_ der: Data) throws -> CertInfo {
        let (cert, _) = try readTLV(der, offset: 0)
        let certParts = try readChildren(cert.content)
        guard certParts.count >= 3 else {
            throw LCSelfSignerError.signingFailed("Invalid X.509 certificate structure.")
        }
        let tbs = try readChildren(certParts[0].content)
        let idxOffset = (!tbs.isEmpty && tbs[0].tag == 0xA0) ? 1 : 0
        guard tbs.count >= idxOffset + 6 else {
            throw LCSelfSignerError.signingFailed("Truncated X.509 TBSCertificate.")
        }

        let serialRaw = tbs[idxOffset].raw
        let serialContent = tbs[idxOffset].content
        let issuerRaw = tbs[idxOffset + 2].raw
        let subjectRaw = tbs[idxOffset + 4].raw
        let cn = extractNameAttribute(fromNameDER: subjectRaw, oidString: "2.5.4.3")
        return CertInfo(
            serialRaw: serialRaw,
            serialContent: serialContent,
            issuerRaw: issuerRaw,
            subjectRaw: subjectRaw,
            commonName: cn
        )
    }

    static func extractLeafCertificateSerial(fromCMS cmsData: Data) -> String? {
        guard !cmsData.isEmpty else { return nil }
        guard let (contentInfo, _) = try? readBERTLV(cmsData, offset: 0),
              contentInfo.tag == 0x30,
              let ciChildren = try? readBERChildren(contentInfo.content),
              ciChildren.count >= 2,
              ciChildren[0].raw == oid("1.2.840.113549.1.7.2"),
              ciChildren[1].tag == 0xA0,
              let explicitContent = try? readBERChildren(ciChildren[1].content),
              let signedDataTLV = explicitContent.first,
              signedDataTLV.tag == 0x30,
              let sdChildren = try? readBERChildren(signedDataTLV.content),
              sdChildren.count >= 4 else {
            return nil
        }

        // 1. Inspect SignerInfo (last SET 0x31 in SignedData) for IssuerAndSerialNumber.
        var signerSerialRaw: Data?
        var signerSerialContent: Data?
        if let signerInfosTLV = sdChildren.last(where: { $0.tag == 0x31 }),
           let signerInfos = try? readBERChildren(signerInfosTLV.content),
           let firstSigner = signerInfos.first,
           firstSigner.tag == 0x30,
           let siFields = try? readBERChildren(firstSigner.content),
           siFields.count >= 2,
           siFields[1].tag == 0x30,
           let iasFields = try? readBERChildren(siFields[1].content),
           iasFields.count >= 2,
           iasFields[1].tag == 0x02 {
            signerSerialRaw = iasFields[1].raw
            signerSerialContent = iasFields[1].content
        }

        // 2. Parse certificates [0] IMPLICIT CertificateSet (tag 0xA0).
        struct CandidateCert {
            let der: Data
            let info: CertInfo
        }
        var candidates: [CandidateCert] = []
        if let certsTLV = sdChildren.first(where: { $0.tag == 0xA0 }),
           let certTLVs = try? readBERChildren(certsTLV.content) {
            for certTLV in certTLVs where certTLV.tag == 0x30 {
                if let info = try? parseCertificateInfo(certTLV.raw) {
                    candidates.append(CandidateCert(der: certTLV.raw, info: info))
                }
            }
        }

        func formatSerial(certDER: Data?, fallbackIntegerContent: Data?) -> String? {
            if let certDER,
               let secCert = SecCertificateCreateWithData(nil, certDER as CFData) {
                var cfError: Unmanaged<CFError>?
                if let serialData = SecCertificateCopySerialNumberData(secCert, &cfError) as Data?,
                   !serialData.isEmpty {
                    return serialData.map { String(format: "%02X", $0) }.joined()
                }
                _ = cfError?.takeRetainedValue()
            }
            guard let raw = fallbackIntegerContent, !raw.isEmpty else { return nil }
            let trimmed = raw.drop(while: { $0 == 0x00 })
            let bytes = trimmed.isEmpty ? Data([0x00]) : Data(trimmed)
            return bytes.map { String(format: "%02X", $0) }.joined()
        }

        // 2a. Match exact leaf certificate referenced by SignerInfo.
        if let targetSerialRaw = signerSerialRaw {
            if let matched = candidates.first(where: { $0.info.serialRaw == targetSerialRaw }) {
                return formatSerial(certDER: matched.der, fallbackIntegerContent: matched.info.serialContent)
            }
            return formatSerial(certDER: nil, fallbackIntegerContent: signerSerialContent)
        }

        // 2b. Fallback: locate leaf certificate by chain topology (subject is not any cert's issuer).
        if !candidates.isEmpty {
            let allIssuers = Set(candidates.map(\.info.issuerRaw))
            let leaf = candidates.first(where: { !allIssuers.contains($0.info.subjectRaw) })
                ?? candidates.first
            if let leaf {
                return formatSerial(certDER: leaf.der, fallbackIntegerContent: leaf.info.serialContent)
            }
        }

        return nil
    }

    private static func readBERTLV(_ data: Data, offset: Int) throws -> (TLV, Int) {
        guard offset + 2 <= data.count else {
            throw LCSelfSignerError.signingFailed("Truncated ASN.1 element.")
        }
        let tag = data[offset]
        let lenByte = data[offset + 1]
        if lenByte == 0x80 {
            guard (tag & 0x20) != 0 else {
                throw LCSelfSignerError.signingFailed("Indefinite length on primitive ASN.1 tag.")
            }
            var cursor = offset + 2
            while cursor + 2 <= data.count {
                if data[cursor] == 0x00 && data[cursor + 1] == 0x00 {
                    let content = data.subdata(in: (offset + 2)..<cursor)
                    let raw = data.subdata(in: offset..<(cursor + 2))
                    return (TLV(tag: tag, raw: raw, content: content), cursor + 2)
                }
                let (_, next) = try readBERTLV(data, offset: cursor)
                guard next > cursor else {
                    throw LCSelfSignerError.signingFailed("ASN.1 parser did not advance.")
                }
                cursor = next
            }
            throw LCSelfSignerError.signingFailed("Unterminated indefinite-length ASN.1 element.")
        }
        return try readTLV(data, offset: offset)
    }

    private static func readBERChildren(_ content: Data) throws -> [TLV] {
        var result: [TLV] = []
        var cursor = 0
        while cursor < content.count {
            let (tlv, next) = try readBERTLV(content, offset: cursor)
            result.append(tlv)
            cursor = next
        }
        return result
    }

    private static func extractNameAttribute(fromNameDER nameDER: Data, oidString: String) -> String? {
        let targetOID = oid(oidString)
        guard let (nameTLV, _) = try? readTLV(nameDER, offset: 0),
              let rdns = try? readChildren(nameTLV.content) else {
            return nil
        }
        for rdn in rdns {
            guard let atvs = try? readChildren(rdn.content) else { continue }
            for atv in atvs {
                guard let kv = try? readChildren(atv.content), kv.count == 2 else { continue }
                if kv[0].raw == targetOID {
                    return String(decoding: kv[1].content, as: UTF8.self)
                }
            }
        }
        return nil
    }

    private static func readTLV(_ data: Data, offset: Int) throws -> (TLV, Int) {
        guard offset + 2 <= data.count else {
            throw LCSelfSignerError.signingFailed("Truncated DER element.")
        }
        let tag = data[offset]
        let lenByte = data[offset + 1]
        let contentLen: Int
        let headerLen: Int
        if (lenByte & 0x80) == 0 {
            contentLen = Int(lenByte)
            headerLen = 2
        } else {
            let numOctets = Int(lenByte & 0x7F)
            guard numOctets > 0, numOctets <= 4, offset + 2 + numOctets <= data.count else {
                throw LCSelfSignerError.signingFailed("Invalid DER length encoding.")
            }
            var acc = 0
            for i in 0..<numOctets {
                acc = (acc << 8) | Int(data[offset + 2 + i])
            }
            contentLen = acc
            headerLen = 2 + numOctets
        }
        let end = offset + headerLen + contentLen
        guard end <= data.count else {
            throw LCSelfSignerError.signingFailed("DER element extends past buffer.")
        }
        let raw = data.subdata(in: offset..<end)
        let content = data.subdata(in: (offset + headerLen)..<end)
        return (TLV(tag: tag, raw: raw, content: content), end)
    }

    private static func readChildren(_ content: Data) throws -> [TLV] {
        var result: [TLV] = []
        var cursor = 0
        while cursor < content.count {
            let (tlv, next) = try readTLV(content, offset: cursor)
            result.append(tlv)
            cursor = next
        }
        return result
    }
}
