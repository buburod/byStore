import ByStoreDomain
import CryptoKit
import Foundation
import OpenSSLShim
import Security

/// Parses copied file bytes within M10. The result is a claim for review and staging.
struct PairingFileFormat {
    static let version: UInt16 = 1

    struct Inspection: Hashable, Sendable, CustomDebugStringConvertible {
        let digest: PairingRecordContentDigest
        let protocols: Set<PairingProtocol>
        var debugDescription: String { "PairingFileInspection(<redacted>)" }

        func resolve(preferred: PairingProtocol?) throws -> PairingProtocol {
            if let preferred, protocols.contains(preferred) { return preferred }
            guard protocols.count == 1, let detected = protocols.first else {
                throw PairingImportFailure.make(.conflictingIdentity)
            }
            return detected
        }
    }

    private static let lockdownNames: Set<String> = [
        "UDID", "WiFiMACAddress", "SystemBUID", "HostID", "EscrowBag",
        "DeviceCertificate", "HostCertificate", "RootCertificate", "HostPrivateKey", "RootPrivateKey"
    ]
    private static let remoteNames: Set<String> = ["identifier", "private_key", "public_key"]

    private let fields: [String: Any]
    let inspection: Inspection

    init(bytes: Data) throws {
        guard !bytes.isEmpty, bytes.count <= ScopedVault.maximumSecretBytes,
              let text = String(data: bytes, encoding: .utf8) ?? String(data: bytes, encoding: .isoLatin1),
              text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") else {
            throw PairingImportFailure.make(.invalidInput)
        }
        // Reject internal subsets and custom entity resolution before either XML reader.
        if let declaration = text.range(of: "<!DOCTYPE") {
            guard let end = text[declaration.upperBound...].firstIndex(of: ">"),
                  !text[declaration.lowerBound..<end].contains("["),
                  !text[text.index(after: end)...].contains("<!DOCTYPE") else {
                throw PairingImportFailure.make(.invalidInput)
            }
        }
        let xml = Data(text.utf8)
        let structure = PairingPlistStructure()
        let parser = XMLParser(data: xml)
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = structure
        guard parser.parse(), structure.complete,
              let fields = (try? PropertyListSerialization.propertyList(from: xml, format: nil)) as? [String: Any] else {
            throw PairingImportFailure.make(.invalidInput)
        }
        self.fields = fields
        let names = Set(fields.keys)
        var protocols: Set<PairingProtocol> = []
        if Self.lockdownNames.isSubset(of: names) { protocols.insert(.lockdown) }
        if Self.remoteNames.isSubset(of: names) { protocols.insert(.remotePairing) }
        guard !protocols.isEmpty else { throw PairingImportFailure.make(.invalidInput) }
        inspection = try Inspection(
            digest: PairingRecordContentDigest(digest: SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))),
            protocols: protocols
        )
    }

    /// The RP file contains the controller's identity. It makes no claim about the target.
    /// The Lockdown file claims both a UDID and a device key, which must agree with the M10 context.
    func validate(for expected: PairingPeerBinding) throws {
        guard inspection.protocols.contains(expected.protocolKind) else {
            throw PairingImportFailure.make(.invalidInput)
        }
        switch expected.protocolKind {
        case .lockdown:
            let claimed = try lockdownPeerClaim(for: expected.deviceID)
            guard claimed == expected else { throw PairingImportFailure.make(.conflictingIdentity) }
            _ = try identifier("SystemBUID")
            _ = try identifier("HostID")
            _ = try identifier("WiFiMACAddress")
            // Escrow may be empty in a valid serialized record.
            guard let escrow = fields["EscrowBag"] as? Data, escrow.count <= 64 * 1024 else {
                throw PairingImportFailure.make(.invalidInput)
            }
            try checkKey("HostPrivateKey", for: "HostCertificate")
            try checkKey("RootPrivateKey", for: "RootCertificate")
        case .remotePairing:
            _ = try identifier("identifier")
            let publicKey = try shortValue("public_key", length: 32)
            var privateKey = try shortValue("private_key", length: 32)
            defer { privateKey.resetBytes(in: 0..<privateKey.count) }
            guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: privateKey),
                  key.publicKey.rawRepresentation == publicKey else {
                throw PairingImportFailure.make(.integrityFailure)
            }
            if fields["alt_irk"] != nil {
                _ = try shortValue("alt_irk", length: 16)
            }
        }
    }

    func lockdownPeerClaim(for device: DeviceID) throws -> PairingPeerBinding {
        let (_, publicKey) = try certificate("DeviceCertificate")
        let digest = try SHA256Digest(bytes: Data(SHA256.hash(data: publicKey)))
        return try PairingPeerBinding(deviceID: device, protocolKind: .lockdown,
            liveIdentifier: identifier("UDID"), publicKeyFingerprint: PublicKeyFingerprint(digest: digest))
    }

    private func identifier(_ name: String) throws -> DevicePeerIdentifier {
        guard let value = fields[name] as? String else { throw PairingImportFailure.make(.invalidInput) }
        do { return try DevicePeerIdentifier(value) }
        catch { throw PairingImportFailure.make(.invalidInput) }
    }

    private func shortValue(_ name: String, length: Int) throws -> Data {
        // The pinned IDevice and RPK serializers use plist Data and base64 strings respectively.
        let value: Data?
        if let data = fields[name] as? Data {
            value = data
        } else if let text = fields[name] as? String, text.utf8.count <= 4 * ((length + 2) / 3) {
            value = Data(base64Encoded: text)
        } else {
            value = nil
        }
        guard let value, value.count == length else { throw PairingImportFailure.make(.invalidInput) }
        return value
    }

    private func certificate(_ name: String) throws -> (der: Data, publicKey: Data) {
        let der = try material(name, labels: ["CERTIFICATE"])
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData),
              SecCertificateCopyData(certificate) as Data == der,
              let key = SecCertificateCopyKey(certificate),
              let publicKey = SecKeyCopyExternalRepresentation(key, nil) as Data? else {
            throw PairingImportFailure.make(.invalidInput)
        }
        return (der, publicKey)
    }

    private func checkKey(_ name: String, for certificateName: String) throws {
        let certificate = try certificate(certificateName)
        var der = try material(name, labels: ["PRIVATE KEY", "RSA PRIVATE KEY"])
        defer { der.resetBytes(in: 0..<der.count) }
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary
        if let privateKey = SecKeyCreateWithData(der as CFData, attributes, nil),
           let key = SecKeyCopyPublicKey(privateKey),
           let publicKey = SecKeyCopyExternalRepresentation(key, nil) as Data? {
            guard publicKey == certificate.publicKey else { throw PairingImportFailure.make(.integrityFailure) }
            return
        }
        // Use the existing library validation for standard PKCS#8 keys. This verifies
        // correspondence locally and cannot grant a device session or act as a trust anchor.
        var matches: Int32 = 0
        var bits: UInt32 = 0
        var rsa: Int32 = 0
        let status = der.withUnsafeBytes { key in
            certificate.der.withUnsafeBytes { cert in
                bystore_pkcs8_matches_certificate(key.bindMemory(to: UInt8.self).baseAddress, key.count,
                    cert.bindMemory(to: UInt8.self).baseAddress, cert.count, &matches, &bits, &rsa, nil, nil)
            }
        }
        guard status == 0, matches == 1 else { throw PairingImportFailure.make(.integrityFailure) }
    }

    private func material(_ name: String, labels: [String]) throws -> Data {
        guard let data = fields[name] as? Data, !data.isEmpty, data.count <= 64 * 1024 else {
            throw PairingImportFailure.make(.invalidInput)
        }
        if data.first == 0x30 { return data }
        guard let text = String(data: data, encoding: .ascii) else { throw PairingImportFailure.make(.invalidInput) }
        let lines = text.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        let base64: String
        if let label = labels.first(where: { lines.first == "-----BEGIN \($0)-----" }) {
            guard lines.count >= 3, lines.last == "-----END \(label)-----" else {
                throw PairingImportFailure.make(.invalidInput)
            }
            base64 = lines.dropFirst().dropLast().joined()
        } else {
            base64 = lines.joined()
        }
        guard let der = Data(base64Encoded: base64), der.first == 0x30 else {
            throw PairingImportFailure.make(.invalidInput)
        }
        return der
    }
}

/// Foundation performs plist decoding. This preliminary XML walk rejects duplicate dictionary
/// keys and caps structural work before Foundation materializes containers.
private final class PairingPlistStructure: NSObject, XMLParserDelegate {
    private struct Element {
        let name: String
        var keys: Set<String> = []
    }
    private var stack: [Element] = []
    private var nodes = 0
    private var key = ""
    var complete: Bool { stack.isEmpty && nodes > 1 }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        nodes += 1
        guard nodes <= 2_048, stack.count < 24,
              (stack.isEmpty ? name == "plist" : stack.last?.name != "key"),
              stack.count != 1 || name == "dict",
              name == "plist" || attributes.isEmpty else {
            parser.abortParsing()
            return
        }
        stack.append(Element(name: name))
        if name == "key" { key = "" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard stack.last?.name == "key" else { return }
        guard string.utf8.count <= 255 - key.utf8.count else {
            parser.abortParsing()
            return
        }
        key += string
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        guard stack.last?.name == "key", let text = String(data: data, encoding: .utf8) else { return }
        self.parser(parser, foundCharacters: text)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard stack.popLast()?.name == name else { parser.abortParsing(); return }
        if name == "key" {
            guard let parent = stack.indices.last, stack[parent].name == "dict",
                  stack[parent].keys.insert(key).inserted else {
                parser.abortParsing()
                return
            }
        }
    }
}
