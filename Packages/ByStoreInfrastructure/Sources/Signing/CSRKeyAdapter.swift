@_spi(PrivateStore) import ByStoreDomain
import CryptoKit
import Foundation
import OpenSSLShim
import Security

/// The M06 adapter uses the existing OpenSSL dependency for the PKCS#10 request and the
/// platform trust store for the returned certificate. Generating a key confers no Portal authority.
enum CSRKeyAdapter {
    static func generate(name: PortalDisplayName, usage: PortalCertificateUsage,
                         privateKey: inout Data) throws -> CertificateSigningRequest {
        // X.520 commonName is bounded to 64 characters. The same validated label is sent to M05.
        guard name.rawValue.unicodeScalars.count <= 64 else { throw IdentitiesRepositoryFailure.invalid() }
        var csr = Data(count: 4 * 1024)
        privateKey = Data(count: 4 * 1024)
        var csrCount = 0
        var keyCount = 0
        let nameBytes = Array(name.rawValue.utf8)
        let result = csr.withUnsafeMutableBytes { csrBytes in
            privateKey.withUnsafeMutableBytes { keyBytes in
                bystore_create_certificate_request(nameBytes, nameBytes.count,
                    csrBytes.bindMemory(to: UInt8.self).baseAddress, csrBytes.count, &csrCount,
                    keyBytes.bindMemory(to: UInt8.self).baseAddress, keyBytes.count, &keyCount)
            }
        }
        guard result == 1, (1...csr.count).contains(csrCount), (1...privateKey.count).contains(keyCount) else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure)
        }
        csr.removeSubrange(csrCount..<csr.count)
        privateKey.removeSubrange(keyCount..<privateKey.count)
        guard let pem = String(data: csr, encoding: .utf8) else { throw IdentitiesRepositoryFailure.invalid() }
        let lines = pem.split(separator: "\n")
        guard lines.count >= 3, lines.first == "-----BEGIN CERTIFICATE REQUEST-----",
              lines.last == "-----END CERTIFICATE REQUEST-----",
              let der = Data(base64Encoded: lines.dropFirst().dropLast().joined()) else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure)
        }
        var digest = [UInt8](repeating: 0, count: 32)
        let verified = der.withUnsafeBytes { bytes in
            bystore_portal_csr_public_key(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &digest)
        }
        guard verified == 1 else { throw IdentitiesRepositoryFailure.make(.integrityFailure) }
        return try CertificateSigningRequest(bytes: csr, digest: SHA256Digest(bytes: Data(SHA256.hash(data: csr))),
            machineName: name, usage: usage, expectedPublicKey: PublicKeyFingerprint(digest: SHA256Digest(bytes: Data(digest))))
    }

    static func verify(_ material: IssuedCertificateMaterial, against binding: CertificateAcquisitionBinding,
        at date: Date, fixtureAnchors: [Data] = []) throws -> (CertificateMetadata, IdentityCertificateMaterialBundle) {
        let leaf = material.leafDER
        let team = material.resource.accountTeam
        let teamBytes = Array(team.appleTeamID.rawValue.utf8)
        var certificateDigest = [UInt8](repeating: 0, count: 32)
        var publicKeyDigest = [UInt8](repeating: 0, count: 32)
        var notBefore: Int64 = 0
        var notAfter: Int64 = 0
        var keyBits: UInt32 = 0
        var isRSA: Int32 = 0
        func reject(_ code: FailureCode = .integrityFailure) -> Failure {
            IdentitiesRepositoryFailure.make(code, operation: material.receipt.operation, scope: material.receipt.scope.scope)
        }
        let status = leaf.withUnsafeBytes { bytes -> Int32 in
            let pointer = bytes.bindMemory(to: UInt8.self).baseAddress
            guard bystore_developer_certificate_matches_team(pointer, bytes.count, teamBytes, teamBytes.count) == 1 else {
                return -1
            }
            return bystore_certificate_metadata(pointer, bytes.count, &certificateDigest, &publicKeyDigest,
                &notBefore, &notAfter, &keyBits, &isRSA, nil, nil)
        }
        guard status == 0, isRSA == 1, keyBits == 2048,
              Data(certificateDigest) == material.certificateID.digest.bytes,
              Data(publicKeyDigest) == binding.fingerprint.digest.bytes,
              let certificate = SecCertificateCreateWithData(nil, leaf as CFData),
              SecCertificateCopyData(certificate) as Data == leaf else { throw reject() }

        let validity = try CertificateValidity(notBefore: Date(timeIntervalSince1970: TimeInterval(notBefore)),
                                               notAfter: Date(timeIntervalSince1970: TimeInterval(notAfter)))
        guard validity.contains(date) else { throw reject(.invalidInput) }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust) == errSecSuccess,
              let trust, SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetVerifyDate(trust, date as CFDate) == errSecSuccess else { throw reject(.unavailable) }
#if DEBUG
        if !fixtureAnchors.isEmpty {
            let anchors = fixtureAnchors.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            guard anchors.count == fixtureAnchors.count,
                  SecTrustSetAnchorCertificates(trust, anchors as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { throw reject() }
        }
#endif
        guard SecTrustEvaluateWithError(trust, nil),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              (2...10).contains(chain.count), SecCertificateCopyData(chain[0]) as Data == leaf else {
            throw reject(.unavailable)
        }
        let metadata = try CertificateMetadata(certificateID: material.certificateID, publicKeyFingerprint: binding.fingerprint,
            subject: nil, issuer: nil, teamClaim: team, remoteCertificateID: AppleResourceID(rawValue: material.resource.resourceID.rawValue),
            validity: validity, issuerTrust: .trusted,
            revocation: CertificateRevocationEvidence(status: .unknown, evidenceLevel: nil, observedAt: nil))
        let bundle = try IdentityCertificateMaterialBundle(certificateID: material.certificateID, leafDER: leaf,
            issuerDER: SecCertificateCopyData(chain[1]) as Data,
            chainDER: chain.dropFirst(2).map { SecCertificateCopyData($0) as Data })
        return (metadata, bundle)
    }
}
