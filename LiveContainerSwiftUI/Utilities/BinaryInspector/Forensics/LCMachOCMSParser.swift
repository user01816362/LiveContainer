//
//  LCMachOCMSParser.swift
//  LiveContainerSwiftUI
//
//  Pure-Swift ASN.1 CMS (PKCS#7 SignedData) X.509 certificate chain extractor
//  and Mach-O CodeDirectory negative special-slot integrity verifier.
//

import CryptoKit
import Foundation
import SwiftASN1

/// Parses CMS (`0xfade0b01`) PKCS#7 `SignedData` blobs and `embedded.mobileprovision`
/// containers to extract X.509 signer certificates, and verifies Mach-O `CodeDirectory`
/// negative special-slot hashes against SuperBlob sub-blobs and bundle files.
enum LCMachOCMSParser {
    private static let maxCertificates = 32
    private static let maxBlobCount = 64
    private static let maxExternalFileBytes = 16 * 1024 * 1024

    // Code signature SuperBlob constants (big-endian)
    private static let csMagicEmbeddedSignature: UInt32 = 0xfade0cc0
    private static let csMagicRequirements: UInt32 = 0xfade0c01
    private static let csMagicCodeDirectory: UInt32 = 0xfade0c02
    private static let csMagicEntitlements: UInt32 = 0xfade7171
    private static let csMagicDEREntitlements: UInt32 = 0xfade7172

    private static let csSlotRequirements: UInt32 = 2
    private static let csSlotEntitlements: UInt32 = 5
    private static let csSlotDEREntitlements: UInt32 = 7

    // ASN.1 OIDs & Universal Tags
    private static let oidSignedData: ASN1ObjectIdentifier = "1.2.840.113549.1.7.2"
    private static let oidCommonName: ASN1ObjectIdentifier = "2.5.4.3"
    private static let oidOrganization: ASN1ObjectIdentifier = "2.5.4.10"
    private static let oidOrganizationalUnit: ASN1ObjectIdentifier = "2.5.4.11"
    private static let asn1SetIdentifier = ASN1Identifier(tagWithNumber: 17, tagClass: .universal)
    private static let asn1UTCTimeIdentifier = ASN1Identifier(tagWithNumber: 23, tagClass: .universal)
    private static let asn1GeneralizedTimeIdentifier = ASN1Identifier(tagWithNumber: 24, tagClass: .universal)
    private static let asn1BMPStringIdentifier = ASN1Identifier(tagWithNumber: 30, tagClass: .universal)

    // MARK: - CMS / PKCS#7 X.509 Certificate Extraction

    /// Extracts all embedded X.509 certificates from a CMS `SignedData` blob (such as
    /// the payload inside Mach-O `csMagicBlobWrapper` `0xfade0b01` or `.mobileprovision`).
    static func parseCMSCertificates(from cmsData: Data) -> [LCMachOCMSSignerCert] {
        guard !cmsData.isEmpty, cmsData.count <= maxExternalFileBytes else {
            return []
        }

        let rootNode: ASN1Node
        if let parsed = try? DER.parse(Array(cmsData)) {
            rootNode = parsed
        } else if let parsed = try? BER.parse(Array(cmsData)) {
            rootNode = parsed
        } else {
            return []
        }

        guard let contentInfoFields = sequenceChildren(of: rootNode), contentInfoFields.count >= 2 else {
            return []
        }

        // Verify ContentInfo.contentType == signedData (1.2.840.113549.1.7.2)
        guard let contentType = try? ASN1ObjectIdentifier(berEncoded: contentInfoFields[0]),
              contentType == oidSignedData else {
            // Fallback: handle a standalone DER X.509 certificate if passed directly
            if let single = parseCertificateNode(rootNode) {
                return [single]
            }
            return []
        }

        // Unwrap ContentInfo.content [0] EXPLICIT SignedData
        let context0 = ASN1Identifier(tagWithNumber: 0, tagClass: .contextSpecific)
        guard contentInfoFields[1].identifier == context0,
              let explicitChildren = constructedChildren(of: contentInfoFields[1]),
              let signedDataNode = explicitChildren.first,
              let signedDataFields = sequenceChildren(of: signedDataNode) else {
            return []
        }

        // Locate certificates [0] IMPLICIT CertificateSet OPTIONAL inside SignedData
        guard let certsContainer = signedDataFields.first(where: { $0.identifier == context0 }),
              let certNodes = constructedChildren(of: certsContainer) else {
            return []
        }

        var results: [LCMachOCMSSignerCert] = []
        var seenFingerprints = Set<String>()
        results.reserveCapacity(min(certNodes.count, maxCertificates))

        for certNode in certNodes.prefix(maxCertificates) {
            guard certNode.identifier == .sequence else { continue }
            if let parsed = parseCertificateNode(certNode) {
                if seenFingerprints.insert(parsed.sha256Fingerprint).inserted {
                    results.append(parsed)
                }
            }
        }
        return results
    }

    /// Parses a single DER-encoded X.509 certificate.
    static func parseCertificateDER(_ certData: Data) -> LCMachOCMSSignerCert? {
        guard !certData.isEmpty, certData.count <= 2 * 1024 * 1024 else { return nil }
        let node: ASN1Node
        if let parsed = try? DER.parse(Array(certData)) {
            node = parsed
        } else if let parsed = try? BER.parse(Array(certData)) {
            node = parsed
        } else {
            return nil
        }
        return parseCertificateNode(node)
    }

    // MARK: - CodeDirectory Negative Special-Slot Verification

    /// Verifies Mach-O `CodeDirectory` negative special slots (`-1` Info.plist, `-2` Requirements,
    /// `-3` CodeResources, `-5` XML Entitlements, `-7` DER Entitlements) against the exact
    /// SuperBlob sub-blobs and optional bundle files on disk.
    static func verifyCodeDirectorySpecialSlots(
        superBlobData: Data,
        codeDirectoryOffset: Int,
        codeDirectoryLength: Int,
        bundleRootURL: URL? = nil
    ) -> [LCMachOCodeDirectorySlotCheck] {
        guard superBlobData.count >= 12,
              readU32BE(superBlobData, at: 0) == csMagicEmbeddedSignature,
              codeDirectoryOffset >= 12,
              codeDirectoryLength >= 44,
              codeDirectoryOffset + codeDirectoryLength <= superBlobData.count,
              readU32BE(superBlobData, at: codeDirectoryOffset) == csMagicCodeDirectory else {
            return []
        }

        let hashOffset = Int(readU32BE(superBlobData, at: codeDirectoryOffset + 16))
        let nSpecialSlots = Int(readU32BE(superBlobData, at: codeDirectoryOffset + 24))
        let hashSize = Int(superBlobData[codeDirectoryOffset + 36])
        let hashType = superBlobData[codeDirectoryOffset + 37]

        guard nSpecialSlots > 0, hashSize >= 16, hashSize <= 64 else {
            return []
        }

        // Index embedded SuperBlob sub-blobs by slot type (full blob bytes including 8-byte header).
        let blobCount = min(Int(readU32BE(superBlobData, at: 8)), maxBlobCount)
        var embeddedBlobs: [UInt32: Data] = [:]
        for idx in 0..<blobCount {
            let entryPos = 12 + idx * 8
            guard entryPos + 8 <= superBlobData.count else { break }
            let slotType = readU32BE(superBlobData, at: entryPos)
            let blobOff = Int(readU32BE(superBlobData, at: entryPos + 4))
            guard blobOff >= 12, blobOff + 8 <= superBlobData.count else { continue }
            let blobMagic = readU32BE(superBlobData, at: blobOff)
            let blobLen = Int(readU32BE(superBlobData, at: blobOff + 4))
            guard blobLen >= 8, blobOff + blobLen <= superBlobData.count else { continue }

            let matchesMagic: Bool
            switch slotType {
            case csSlotRequirements:
                matchesMagic = (blobMagic == csMagicRequirements)
            case csSlotEntitlements:
                matchesMagic = (blobMagic == csMagicEntitlements)
            case csSlotDEREntitlements:
                matchesMagic = (blobMagic == csMagicDEREntitlements)
            default:
                matchesMagic = false
            }
            if matchesMagic {
                embeddedBlobs[slotType] = Data(superBlobData[blobOff..<(blobOff + blobLen)])
            }
        }

        struct SpecialSlotSpec {
            let negativeSlot: Int
            let id: String
            let name: String
            let embeddedSlotType: UInt32?
            let bundleRelativeFile: String?
        }

        let specs: [SpecialSlotSpec] = [
            SpecialSlotSpec(negativeSlot: 1, id: "slot_-1_info_plist", name: "Info.plist (-1)", embeddedSlotType: nil, bundleRelativeFile: "Info.plist"),
            SpecialSlotSpec(negativeSlot: 2, id: "slot_-2_requirements", name: "Requirements (-2)", embeddedSlotType: csSlotRequirements, bundleRelativeFile: nil),
            SpecialSlotSpec(negativeSlot: 3, id: "slot_-3_code_resources", name: "CodeResources (-3)", embeddedSlotType: nil, bundleRelativeFile: "_CodeSignature/CodeResources"),
            SpecialSlotSpec(negativeSlot: 5, id: "slot_-5_entitlements_xml", name: "XML Entitlements (-5)", embeddedSlotType: csSlotEntitlements, bundleRelativeFile: nil),
            SpecialSlotSpec(negativeSlot: 7, id: "slot_-7_entitlements_der", name: "DER Entitlements (-7)", embeddedSlotType: csSlotDEREntitlements, bundleRelativeFile: nil)
        ]

        var checks: [LCMachOCodeDirectorySlotCheck] = []
        for spec in specs where spec.negativeSlot <= nSpecialSlots {
            let slotRelOffset = hashOffset - (spec.negativeSlot * hashSize)
            guard slotRelOffset >= 0, slotRelOffset + hashSize <= codeDirectoryLength else {
                continue
            }
            let expectedStart = codeDirectoryOffset + slotRelOffset
            let expectedHash = Data(superBlobData[expectedStart..<(expectedStart + hashSize)])
            let expectedIsAllZero = expectedHash.allSatisfy { $0 == 0 }

            let payloadData: Data?
            if let slotType = spec.embeddedSlotType {
                payloadData = embeddedBlobs[slotType]
            } else if let relFile = spec.bundleRelativeFile, let bundleRootURL {
                let candidateURL = bundleRootURL.appendingPathComponent(relFile)
                payloadData = readBoundedFileData(at: candidateURL)
            } else {
                payloadData = nil
            }

            // Skip unused special slots whose expected digest is all zeroes and have no corresponding payload.
            if expectedIsAllZero && payloadData == nil {
                continue
            }

            let expectedPrefix = hexPrefix(expectedHash)
            guard let payloadData else {
                checks.append(LCMachOCodeDirectorySlotCheck(
                    id: spec.id,
                    slotName: spec.name,
                    expectedHashPrefix: expectedPrefix,
                    actualHashPrefix: nil,
                    status: "unverified"
                ))
                continue
            }

            guard let actualHash = computeCodeDirectoryHash(data: payloadData, hashType: hashType, hashSize: hashSize) else {
                checks.append(LCMachOCodeDirectorySlotCheck(
                    id: spec.id,
                    slotName: spec.name,
                    expectedHashPrefix: expectedPrefix,
                    actualHashPrefix: nil,
                    status: "unverified"
                ))
                continue
            }

            let actualPrefix = hexPrefix(actualHash)
            let matched = !expectedIsAllZero && (actualHash == expectedHash)
            checks.append(LCMachOCodeDirectorySlotCheck(
                id: spec.id,
                slotName: spec.name,
                expectedHashPrefix: expectedPrefix,
                actualHashPrefix: actualPrefix,
                status: matched ? "matched" : "mismatch"
            ))
        }

        return checks
    }

    // MARK: - X.509 Certificate Node Parsing

    private static func parseCertificateNode(_ certNode: ASN1Node) -> LCMachOCMSSignerCert? {
        guard let certFields = sequenceChildren(of: certNode),
              let tbsNode = certFields.first,
              let tbsFields = sequenceChildren(of: tbsNode),
              tbsFields.count >= 6 else {
            return nil
        }

        // TBSCertificate: optional [0] EXPLICIT version precedes serialNumber.
        let versionTag = ASN1Identifier(tagWithNumber: 0, tagClass: .contextSpecific)
        let offset = (tbsFields[0].identifier == versionTag) ? 1 : 0
        // Indices after offset: 0=serialNumber, 1=signature, 2=issuer, 3=validity, 4=subject
        guard tbsFields.count > offset + 4 else { return nil }

        let validityNode = tbsFields[offset + 3]
        let subjectNode = tbsFields[offset + 4]

        let (notBefore, notAfter) = parseValidity(validityNode)
        let subject = parseDistinguishedName(subjectNode)

        let rawCertDER = Data(certNode.encodedBytes)
        let fingerprint = SHA256.hash(data: rawCertDER).map { String(format: "%02x", $0) }.joined()

        let commonName = subject.commonName
            ?? subject.organization
            ?? subject.organizationalUnit
            ?? "Unknown Certificate"

        return LCMachOCMSSignerCert(
            id: fingerprint,
            commonName: commonName,
            organization: subject.organization,
            organizationalUnit: subject.organizationalUnit,
            sha256Fingerprint: fingerprint,
            notBefore: notBefore,
            notAfter: notAfter
        )
    }

    private struct DistinguishedName {
        var commonName: String?
        var organization: String?
        var organizationalUnit: String?
    }

    private static func parseDistinguishedName(_ nameNode: ASN1Node) -> DistinguishedName {
        var result = DistinguishedName()
        guard let rdnNodes = sequenceChildren(of: nameNode) else { return result }

        for rdn in rdnNodes {
            guard rdn.identifier == asn1SetIdentifier,
                  let atvNodes = constructedChildren(of: rdn) else {
                continue
            }
            for atv in atvNodes {
                guard let pair = sequenceChildren(of: atv), pair.count >= 2,
                      let oid = try? ASN1ObjectIdentifier(berEncoded: pair[0]),
                      let text = decodeASN1String(pair[1]), !text.isEmpty else {
                    continue
                }
                switch oid {
                case oidCommonName:
                    if result.commonName == nil { result.commonName = text }
                case oidOrganization:
                    if result.organization == nil { result.organization = text }
                case oidOrganizationalUnit:
                    if result.organizationalUnit == nil { result.organizationalUnit = text }
                default:
                    break
                }
            }
        }
        return result
    }

    private static func parseValidity(_ node: ASN1Node) -> (notBefore: String?, notAfter: String?) {
        guard let fields = sequenceChildren(of: node), fields.count >= 2 else {
            return (nil, nil)
        }
        return (decodeASN1Time(fields[0]), decodeASN1Time(fields[1]))
    }

    private static func decodeASN1Time(_ node: ASN1Node) -> String? {
        guard case .primitive(let rawBytes) = node.content,
              let raw = String(bytes: rawBytes, encoding: .ascii),
              !raw.isEmpty else {
            return nil
        }

        // UTCTime: YYMMDDHHMMSSZ (RFC 5280: 50-99 => 19xx, 00-49 => 20xx)
        if node.identifier == asn1UTCTimeIdentifier && raw.count >= 12 {
            let chars = Array(raw)
            guard let yy = Int(String(chars[0..<2])) else { return raw }
            let year = yy >= 50 ? 1900 + yy : 2000 + yy
            let month = String(chars[2..<4])
            let day = String(chars[4..<6])
            let hour = String(chars[6..<8])
            let min = String(chars[8..<10])
            let sec = String(chars[10..<12])
            return String(format: "%04d-%@-%@T%@:%@:%@Z", year, month, day, hour, min, sec)
        }

        // GeneralizedTime: YYYYMMDDHHMMSSZ
        if node.identifier == asn1GeneralizedTimeIdentifier && raw.count >= 14 {
            let chars = Array(raw)
            let year = String(chars[0..<4])
            let month = String(chars[4..<6])
            let day = String(chars[6..<8])
            let hour = String(chars[8..<10])
            let min = String(chars[10..<12])
            let sec = String(chars[12..<14])
            return "\(year)-\(month)-\(day)T\(hour):\(min):\(sec)Z"
        }

        return raw
    }

    private static func decodeASN1String(_ node: ASN1Node) -> String? {
        guard case .primitive(let bytes) = node.content else { return nil }
        // BMPString (tag 30) is UTF-16BE
        if node.identifier == asn1BMPStringIdentifier {
            return String(data: Data(bytes), encoding: .utf16BigEndian)
        }
        if let utf8 = String(bytes: bytes, encoding: .utf8) {
            return utf8
        }
        return String(data: Data(bytes), encoding: .isoLatin1)
    }

    // MARK: - Low-Level Helpers

    private static func sequenceChildren(of node: ASN1Node) -> [ASN1Node]? {
        guard node.identifier == .sequence else { return nil }
        return constructedChildren(of: node)
    }

    private static func constructedChildren(of node: ASN1Node) -> [ASN1Node]? {
        guard case .constructed(let children) = node.content else { return nil }
        return Array(children)
    }

    private static func computeCodeDirectoryHash(data: Data, hashType: UInt8, hashSize: Int) -> Data? {
        let fullDigest: Data
        switch hashType {
        case 1: // CS_HASHTYPE_SHA1
            fullDigest = Data(Insecure.SHA1.hash(data: data))
        case 2, 3: // CS_HASHTYPE_SHA256 / CS_HASHTYPE_SHA256_TRUNCATED
            fullDigest = Data(SHA256.hash(data: data))
        case 4: // CS_HASHTYPE_SHA384
            fullDigest = Data(SHA384.hash(data: data))
        default:
            return nil
        }
        guard fullDigest.count >= hashSize else { return nil }
        return Data(fullDigest.prefix(hashSize))
    }

    private static func readBoundedFileData(at url: URL) -> Data? {
        guard let reader = try? LCBoundedFileReader(url: url),
              reader.fileSize <= UInt64(maxExternalFileBytes) else {
            return nil
        }
        return try? reader.readData(offset: 0, count: Int(reader.fileSize))
    }

    private static func hexPrefix(_ data: Data, byteCount: Int = 8) -> String {
        data.prefix(byteCount).map { String(format: "%02x", $0) }.joined()
    }

    private static func readU32BE(_ data: Data, at offset: Int) -> UInt32 {
        guard let raw = data.lcReadUInt32(at: offset) else { return 0 }
        return raw.bigEndian
    }
}
