import ByStoreDomain
import CryptoKit
import Foundation
import OpenSSLShim

/// M06's bounded PKCS#12 codec. It inspects DER before OpenSSL is allowed to perform a MAC or
/// password-based decryption, imports only a single RSA identity, stages its key and certificate
/// bytes through the existing M17 vault, and produces only encrypted PKCS#12 for export.
public struct ProtectedPKCS12Codec: Sendable {
    private let inputAccess: any VaultSecretInputAccess
    private let identities: IdentitiesRepository?

    public init(inputAccess: any VaultSecretInputAccess, identities: IdentitiesRepository) {
        self.inputAccess = inputAccess
        self.identities = identities
    }

    // Export needs no staging authority. Imports through this initializer fail closed.
    init(inputAccess: any VaultSecretInputAccess, vault: ScopedVault) {
        self.inputAccess = inputAccess
        identities = nil
    }

    /// A software PKCS#8 key must be recoverable from the exact protected reference and
    /// match its certificate. Handles and platform-restricted keys cannot satisfy this check.
    static func validateExportableKey(_ key: UnsafeRawBufferPointer, certificate: Data,
                                      deadline: MonotonicDeadline, operation: OperationIdentity, scope: Scope) throws {
        let fence = OperationFence(deadline: deadline, operation: operation, scope: scope)
        try fence.check()
        guard !key.isEmpty, key.count <= 64 * 1024, !certificate.isEmpty, certificate.count <= 1_048_576 else {
            throw failure(.userRejected, operation: operation, scope: scope)
        }
        var matches: Int32 = 0
        var bits: UInt32 = 0
        var isRSA: Int32 = 0
        let status = certificate.withUnsafeBytes { cert in
            bystore_pkcs8_matches_certificate(key.bindMemory(to: UInt8.self).baseAddress, key.count,
                cert.bindMemory(to: UInt8.self).baseAddress, cert.count, &matches, &bits, &isRSA,
                openSSLCheck, Unmanaged.passUnretained(fence).toOpaque())
        }
        try fence.check()
        guard status == 0, matches == 1, isRSA == 1, (2048...8192).contains(bits) else {
            throw failure(.userRejected, operation: operation, scope: scope)
        }
    }

    /// Reads one presentation-issued container and optional password, verifies it, and returns a
    /// staged M06 candidate. No active identity is changed; approval and commit remain M06 work.
    public func importCandidate(_ input: ProtectedIdentityInput) async throws -> IdentityCandidate {
        var now = Self.now
        try input.validate(at: now)
        guard Self.supportedIdentityScope(input.scope, generations: input.generations) else {
            throw Self.failure(.invalidInput, operation: input.operation, scope: input.scope)
        }

        let fence = OperationFence(deadline: input.deadline, operation: input.operation, scope: input.scope)
        try fence.check()
        let inputAuthorization = try VaultScope(
            owner: .identities,
            operation: input.operation,
            scope: input.scope,
            generations: input.generations,
            allowedActions: [.store],
            allowedPurposes: Set([.signingKey, .identityImportPassword]),
            deadline: input.deadline
        )
        var container = try Self.read(input.material, using: inputAuthorization, access: inputAccess,
                                      maximumBytes: input.maximumByteCount, now: now,
                                      operation: input.operation, scope: input.scope)
        defer { if !container.isEmpty { container.resetBytes(in: 0..<container.count) } }
        try fence.check()
        var password = Data()
        defer { if !password.isEmpty { password.resetBytes(in: 0..<password.count) } }
        if let passwordInput = input.password {
            try fence.check()
            password = try Self.read(passwordInput, using: inputAuthorization, access: inputAccess,
                                     maximumBytes: 256, now: Self.now,
                                     operation: input.operation, scope: input.scope)
            try fence.check()
        }
        try Self.validatePassword(password, operation: input.operation, scope: input.scope)

        try fence.check()
        var scanned: DecodedP12
        do {
            scanned = try Self.scanAndDecode(container, password: password, fence: fence,
                                             operation: input.operation, scope: input.scope)
        } catch is DERError {
            throw Self.failure(.invalidInput, operation: input.operation, scope: input.scope)
        }
        defer { scanned.clearPrivateKey() }
        var privateKey = scanned.privateKeyDER
        defer { if !privateKey.isEmpty { privateKey.resetBytes(in: 0..<privateKey.count) } }

        let candidateID = UUID()
        let material = try Self.selectIdentityMaterial(privateKey: privateKey, certificates: scanned.certificates,
                                                       fence: fence, operation: input.operation, scope: input.scope)
        try fence.check()
        let certificateDigest = SHA256.hash(data: material.leaf)
        let certificateID = CertificateID(digest: try SHA256Digest(bytes: Data(certificateDigest)))
        let fingerprint = PublicKeyFingerprint(digest: try SHA256Digest(bytes: material.publicKeyDigest))
        guard let accountID = input.scope.accountID, let teamID = input.scope.teamID else {
            throw Self.failure(.invalidInput, operation: input.operation, scope: input.scope)
        }
        let accountTeam = AccountTeamKey(accountID: accountID, appleTeamID: teamID)
        let signingKey = SigningIdentityKey(
            certificateID: certificateID,
            keyID: KeyID(candidateID),
            publicKeyFingerprint: fingerprint,
            accountTeam: accountTeam
        )
        let certificateBundle = try IdentityCertificateMaterialBundle(
            certificateID: certificateID,
            leafDER: material.leaf,
            issuerDER: material.issuer,
            chainDER: material.chain
        ).encodedForVault()

        let validity = try CertificateValidity(
            notBefore: Date(timeIntervalSince1970: TimeInterval(material.notBefore)),
            notAfter: Date(timeIntervalSince1970: TimeInterval(material.notAfter))
        )
        try fence.check()
        guard let identities else {
            throw Self.failure(.unavailable, operation: input.operation, scope: input.scope)
        }
        let candidate = try await identities.stagePKCS12Candidate(
            id: candidateID, signingKey: signingKey, privateKey: privateKey,
            certificateBundle: certificateBundle, certificateInputID: Self.certificateInputID(candidateID),
            evidence: IdentityImportEvidence(inputDigest: SHA256Digest(bytes: Data(SHA256.hash(data: container))),
                                             risks: scanned.risks),
            validity: validity, input: input
        )
        now = Self.now
        try candidate.validate(at: now)
        return candidate
    }

    /// Internal for M06's existing protected transfer path and independent implementation tests.
    /// The caller still routes these encrypted bytes through ExportProtection and M17 ExportLease.
    func encodeEncryptedContainer(
        privateKeyDER: Data,
        leafCertificateDER: Data,
        chainDER: [Data],
        password: Data,
        deadline: MonotonicDeadline,
        operation: OperationIdentity,
        scope: Scope
    ) throws -> Data {
        let fence = OperationFence(deadline: deadline, operation: operation, scope: scope)
        try fence.check()
        guard !privateKeyDER.isEmpty, privateKeyDER.count <= 64 * 1024,
              !leafCertificateDER.isEmpty, leafCertificateDER.count <= 1_048_576,
              chainDER.count <= 8,
              chainDER.allSatisfy({ !$0.isEmpty && $0.count <= 1_048_576 }),
              !password.isEmpty, password.count <= 256,
              !password.contains(0), String(data: password, encoding: .utf8) != nil else {
            throw Self.failure(.invalidInput, operation: operation, scope: scope)
        }
        do {
            let budget = DERBudget()
            var reader = DERReader(privateKeyDER, budget: budget)
            defer { reader.clear() }
            guard let root = try reader.singleRoot() else { throw DERError.invalid }
            try reader.validatePrivateKeyInfo(root)
            for certificate in [leafCertificateDER] + chainDER {
                try reader.validateCertificateDER(certificate, depth: 0)
            }
        } catch is DERError {
            throw Self.failure(.invalidInput, operation: operation, scope: scope)
        }
        try fence.check()
        let selected = try Self.selectIdentityMaterial(privateKey: privateKeyDER,
                                                       certificates: [leafCertificateDER] + chainDER,
                                                       fence: fence, operation: operation, scope: scope)
        let selectedChain = [selected.issuer].compactMap { $0 } + selected.chain
        guard selected.leaf == leafCertificateDER, selectedChain == chainDER else {
            throw Self.failure(.invalidInput, operation: operation, scope: scope)
        }
        try fence.check()
        var chainFrame = Data()
        Self.appendUInt32(UInt32(chainDER.count), to: &chainFrame)
        for item in chainDER {
            Self.appendUInt32(UInt32(item.count), to: &chainFrame)
            chainFrame.append(item)
        }
        var output: UnsafeMutablePointer<UInt8>?
        var outputLength = 0
        let status = privateKeyDER.withUnsafeBytes { key in
            leafCertificateDER.withUnsafeBytes { leaf in
                chainFrame.withUnsafeBytes { chain in
                    password.withUnsafeBytes { pass in
                        bystore_p12_export(
                            key.bindMemory(to: UInt8.self).baseAddress, key.count,
                            leaf.bindMemory(to: UInt8.self).baseAddress, leaf.count,
                            chain.bindMemory(to: UInt8.self).baseAddress, chain.count,
                            pass.bindMemory(to: UInt8.self).baseAddress, pass.count,
                            Self.openSSLCheck, Unmanaged.passUnretained(fence).toOpaque(),
                            &output, &outputLength
                        )
                    }
                }
            }
        }
        defer { if !chainFrame.isEmpty { chainFrame.resetBytes(in: 0..<chainFrame.count) } }
        guard status == 0, let output, outputLength > 0,
              outputLength <= 8 * 1024 * 1024 else {
            bystore_p12_clear_free(output, outputLength > 0 ? outputLength : 0)
            throw Self.failure(Self.failureCode(status), operation: operation, scope: scope)
        }
        defer { bystore_p12_clear_free(output, outputLength) }
        try fence.check()
        return Data(bytes: output, count: outputLength)
    }

    private static func scanAndDecode(
        _ container: Data,
        password: Data,
        fence: OperationFence,
        operation: OperationIdentity,
        scope: Scope
    ) throws -> DecodedP12 {
        guard container.count <= ProtectedIdentityInput.maximumInputBytes else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        let budget = DERBudget()
        var reader = DERReader(container, budget: budget)
        defer { reader.clear() }
        guard let pfx = try reader.singleRoot(maximumElements: 8_192) else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        try reader.validateConstructedTree(pfx)
        guard pfx.tag == 0x30 else { throw failure(.invalidInput, operation: operation, scope: scope) }
        let fields = try reader.children(of: pfx)
        guard fields.count == 2 || fields.count == 3,
              try reader.integer(fields[0]) == 3 else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        let authSafe = try parseContentInfo(fields[1], reader: &reader, operation: operation, scope: scope)
        guard case .data(let authSafeBytes) = authSafe else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        let mac = fields.count == 3
            ? try parseMacData(fields[2], reader: &reader, passwordLength: password.count,
                               operation: operation, scope: scope)
            : nil
        var state = P12DecodeState(budget: budget, operation: operation, scope: scope,
                                   password: password, fence: fence)
        defer { state.clearPrivateKeys() }
        if password.isEmpty { state.risks.insert(.emptyPassword) }
        if let mac {
            state.risks.formUnion(mac.risks)
            try state.work.consume(mac.work, operation: operation, scope: scope)
        } else {
            state.risks.insert(.missingMacData)
        }
        var authReader = DERReader(authSafeBytes.bytes, budget: budget, baseDepth: authSafeBytes.depth)
        defer { authReader.clear() }
        var safeEntries: [SafeContentEntry] = []
        defer { safeEntries.removeAll(keepingCapacity: false) }
        guard let authRoot = try authReader.singleRoot() else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        guard authRoot.tag == 0x30 else { throw failure(.invalidInput, operation: operation, scope: scope) }
        let safeInfos = try authReader.children(of: authRoot)
        guard safeInfos.count <= 8 else { throw failure(.invalidInput, operation: operation, scope: scope) }
        for info in safeInfos {
            safeEntries.append(try parseSafeContent(info, reader: &authReader,
                                                    work: &state.work, passwordLength: password.count,
                                                    operation: operation, scope: scope))
        }
        if let mac {
            try fence.check()
            let authSafeData = authSafeBytes.bytes
            let status = authSafeData.withUnsafeBytes { source in
                mac.digest.withUnsafeBytes { digest in
                    mac.salt.withUnsafeBytes { salt in
                        password.withUnsafeBytes { pass in
                            bystore_p12_verify_mac(
                                source.bindMemory(to: UInt8.self).baseAddress, source.count,
                                digest.bindMemory(to: UInt8.self).baseAddress, digest.count,
                                salt.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                mac.iterations, mac.digestOID == OID.sha256 ? 1 : 0,
                                pass.bindMemory(to: UInt8.self).baseAddress, pass.count,
                                openSSLCheck, Unmanaged.passUnretained(fence).toOpaque()
                            )
                        }
                    }
                }
            }
            guard status == 0 else {
                // A present, invalid MAC is terminal; never retry as a no-MAC legacy import.
                throw failure(failureCode(status), operation: operation, scope: scope)
            }
        }
        for entry in safeEntries {
            try fence.check()
            switch entry {
            case .plain(let bytes):
                try processSafeContents(bytes, readerBudget: budget, state: &state, nestedDepth: 0)
            case .encrypted(let encrypted):
                // The encrypted AuthenticatedSafe layer can use a weaker PBE profile
                // independently of the key bag. Its detected risk must be part of the
                // same M06 acknowledgement set before any plaintext is accepted.
                state.risks.formUnion(encrypted.plan.risks)
                var clear = try decrypt(encrypted, state: &state)
                defer { if !clear.isEmpty { clear.resetBytes(in: 0..<clear.count) } }
                let plaintext = SensitiveBytes(clear, depth: encrypted.depth)
                try processSafeContents(plaintext, readerBudget: budget, state: &state, nestedDepth: 0)
            }
        }
        guard state.keyBagCount == 1, state.certificates.count >= 1,
              state.certificates.count <= 9 else {
            state.clearPrivateKeys()
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        if let payload = state.encryptedPrivateKey {
            var plaintext = try decrypt(payload, state: &state)
            defer { if !plaintext.isEmpty { plaintext.resetBytes(in: 0..<plaintext.count) } }
            var keyReader = DERReader(Data(), budget: budget)
            defer { keyReader.clear() }
            try keyReader.validatePrivateKeyDER(plaintext, depth: payload.depth)
            state.privateKeys.append(plaintext)
        }
        try fence.check()
        return try state.finish()
    }

    private static func parseContentInfo(
        _ element: DERElement,
        reader: inout DERReader,
        operation: OperationIdentity,
        scope: Scope
    ) throws -> ParsedContentInfo {
        guard element.tag == 0x30 else { throw failure(.invalidInput, operation: operation, scope: scope) }
        let fields = try reader.children(of: element)
        guard fields.count == 2 else { throw failure(.invalidInput, operation: operation, scope: scope) }
        let oid = try reader.oid(fields[0])
        guard fields[1].tag == 0xa0 else { throw failure(.invalidInput, operation: operation, scope: scope) }
        switch oid {
        case OID.pkcs7Data:
            let octets = try reader.singleChild(fields[1], expectedTag: 0x04)
            return .data(SensitiveBytes(reader.data(octets.content), depth: octets.depth + 1))
        default:
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
    }

    private static func parseSafeContent(
        _ element: DERElement,
        reader: inout DERReader,
        work: inout KDFWorkBudget,
        passwordLength: Int,
        operation: OperationIdentity,
        scope: Scope
    ) throws -> SafeContentEntry {
        guard element.tag == 0x30 else { throw failure(.invalidInput, operation: operation, scope: scope) }
        let fields = try reader.children(of: element)
        guard fields.count == 2 else { throw failure(.invalidInput, operation: operation, scope: scope) }
        let oid = try reader.oid(fields[0])
        guard fields[1].tag == 0xa0 else { throw failure(.invalidInput, operation: operation, scope: scope) }
        switch oid {
        case OID.pkcs7Data:
            let octets = try reader.singleChild(fields[1], expectedTag: 0x04)
            return .plain(SensitiveBytes(reader.data(octets.content), depth: octets.depth + 1))
        case OID.pkcs7EncryptedData:
            return .encrypted(try parseEncryptedData(fields[1], reader: &reader, operation: operation,
                                                     scope: scope, passwordLength: passwordLength,
                                                     work: &work))
        default:
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
    }

    private static func parseEncryptedData(
        _ wrapper: DERElement,
        reader: inout DERReader,
        operation: OperationIdentity,
        scope: Scope,
        passwordLength: Int,
        work: inout KDFWorkBudget
    ) throws -> EncryptedPayload {
        let encryptedData = try reader.singleChild(wrapper, expectedTag: 0x30)
        let fields = try reader.children(of: encryptedData)
        // The admitted profile is EncryptedData v0. Unprotected attributes belong to
        // a different version and must not be silently ignored.
        guard fields.count == 2,
              try reader.integer(fields[0]) == 0,
              fields[1].tag == 0x30 else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        let contentFields = try reader.children(of: fields[1])
        guard contentFields.count == 3,
              try reader.oid(contentFields[0]) == OID.pkcs7Data else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        let plan = try parsePBEAlgorithm(contentFields[1], reader: &reader,
                                         passwordLength: passwordLength, operation: operation, scope: scope)
        try work.add(plan.work, operation: operation, scope: scope)
        let ciphertext = contentFields[2]
        guard ciphertext.tag == 0x80, !ciphertext.content.isEmpty,
              ciphertext.content.count <= ProtectedIdentityInput.maximumInputBytes else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        return EncryptedPayload(
            algorithmDER: reader.data(contentFields[1].whole),
            ciphertext: reader.data(ciphertext.content),
            plan: plan,
            depth: ciphertext.depth + 1
        )
    }

    private static func parseMacData(
        _ element: DERElement,
        reader: inout DERReader,
        passwordLength: Int,
        operation: OperationIdentity,
        scope: Scope
    ) throws -> ParsedMacData {
        guard element.tag == 0x30 else { throw failure(.invalidInput, operation: operation, scope: scope) }
        let fields = try reader.children(of: element)
        guard fields.count == 2 || fields.count == 3,
              fields[0].tag == 0x30 else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        let digestInfo = try reader.children(of: fields[0])
        guard digestInfo.count == 2,
              digestInfo[0].tag == 0x30,
              digestInfo[1].tag == 0x04 else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        let algorithm = try reader.children(of: digestInfo[0])
        guard algorithm.count == 1 || algorithm.count == 2 else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        if algorithm.count == 2 {
            guard algorithm[1].tag == 0x05, reader.data(algorithm[1].content).isEmpty else {
                throw failure(.invalidInput, operation: operation, scope: scope)
            }
        }
        let digestOID = try reader.oid(algorithm[0])
        let digestLength: Int
        var risks: Set<IdentityImportRisk> = []
        switch digestOID {
        case OID.sha256: digestLength = 32
        case OID.sha1: digestLength = 20; risks.insert(.sha1Protection)
        default: throw failure(.invalidInput, operation: operation, scope: scope)
        }
        let expectedDigest = reader.data(digestInfo[1].content)
        guard expectedDigest.count == digestLength,
              fields[1].tag == 0x04 else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        let saltLength = fields[1].content.count
        guard (8...64).contains(saltLength) else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        let iterations: UInt64
        if fields.count == 3 {
            iterations = try reader.integer(fields[2])
        } else {
            iterations = 1
        }
        guard (1...1_200_000).contains(iterations) else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        if iterations < 600_000 { risks.insert(.reducedProtection) }
        let initialBlocks = try pkcs12KDFInitialBlocks(saltLength: saltLength,
                                                       utf8PasswordLength: passwordLength,
                                                       operation: operation, scope: scope)
        let (work, overflow) = initialBlocks.addingReportingOverflow(iterations - 1)
        guard !overflow else { throw failure(.invalidInput, operation: operation, scope: scope) }
        return ParsedMacData(
            work: work,
            risks: risks,
            digestOID: digestOID,
            digest: expectedDigest,
            salt: reader.data(fields[1].content),
            iterations: iterations
        )
    }

    private static func parsePBEAlgorithm(
        _ element: DERElement,
        reader: inout DERReader,
        passwordLength: Int,
        operation: OperationIdentity,
        scope: Scope
    ) throws -> PBEPlan {
        guard element.tag == 0x30 else { throw failure(.invalidInput, operation: operation, scope: scope) }
        let fields = try reader.children(of: element)
        guard fields.count == 2, fields[1].tag == 0x30 else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        let oid = try reader.oid(fields[0])
        let params = try reader.children(of: fields[1])
        switch oid {
        case OID.pbes2:
            guard params.count == 2,
                  params[0].tag == 0x30,
                  params[1].tag == 0x30 else {
                throw failure(.invalidInput, operation: operation, scope: scope)
            }
            let kdfFields = try reader.children(of: params[0])
            guard kdfFields.count == 2,
                  try reader.oid(kdfFields[0]) == OID.pbkdf2,
                  kdfFields[1].tag == 0x30 else {
                throw failure(.invalidInput, operation: operation, scope: scope)
            }
            let pbkdf = try reader.children(of: kdfFields[1])
            guard pbkdf.count >= 2, pbkdf.count <= 4, pbkdf[0].tag == 0x04 else {
                throw failure(.invalidInput, operation: operation, scope: scope)
            }
            let saltLength = pbkdf[0].content.count
            let rounds = try reader.integer(pbkdf[1])
            guard (8...64).contains(saltLength), (1...1_200_000).contains(rounds) else {
                throw failure(.invalidInput, operation: operation, scope: scope)
            }
            let encryption = try reader.children(of: params[1])
            guard encryption.count == 2,
                  encryption[1].tag == 0x04, encryption[1].content.count == 16 else {
                throw failure(.invalidInput, operation: operation, scope: scope)
            }
            let cipherOID = try reader.oid(encryption[0])
            let keyLength: Int
            switch cipherOID {
            case OID.aes128CBC: keyLength = 16
            case OID.aes256CBC: keyLength = 32
            default: throw failure(.invalidInput, operation: operation, scope: scope)
            }
            var prfOID = OID.hmacSHA1
            var keyLengthFromParams: Int?
            var prfWasSpecified = false
            for parameter in pbkdf.dropFirst(2) {
                if parameter.tag == 0x02 {
                    guard keyLengthFromParams == nil, !prfWasSpecified else {
                        throw failure(.invalidInput, operation: operation, scope: scope)
                    }
                    let parsed = try reader.integer(parameter)
                    guard parsed <= UInt64(Int.max) else {
                        throw failure(.invalidInput, operation: operation, scope: scope)
                    }
                    keyLengthFromParams = Int(parsed)
                } else if parameter.tag == 0x30 {
                    guard !prfWasSpecified else { throw failure(.invalidInput, operation: operation, scope: scope) }
                    prfWasSpecified = true
                    let prf = try reader.children(of: parameter)
                    guard prf.count == 1 || prf.count == 2 else {
                        throw failure(.invalidInput, operation: operation, scope: scope)
                    }
                    if prf.count == 2 {
                        guard prf[1].tag == 0x05, reader.data(prf[1].content).isEmpty else {
                            throw failure(.invalidInput, operation: operation, scope: scope)
                        }
                    }
                    prfOID = try reader.oid(prf[0])
                } else {
                    throw failure(.invalidInput, operation: operation, scope: scope)
                }
            }
            guard keyLengthFromParams.map({ $0 == keyLength }) ?? true else {
                throw failure(.invalidInput, operation: operation, scope: scope)
            }
            let digestLength: UInt64
            var risks: Set<IdentityImportRisk> = []
            if cipherOID == OID.aes128CBC { risks.insert(.aes128Protection) }
            if rounds < 600_000 { risks.insert(.reducedProtection) }
            switch prfOID {
            case OID.hmacSHA256: digestLength = 32
            case OID.hmacSHA1: digestLength = 20; risks.insert(.sha1Protection)
            default: throw failure(.invalidInput, operation: operation, scope: scope)
            }
            let blocks = UInt64((keyLength + Int(digestLength) - 1) / Int(digestLength))
            // PBKDF2 computes U1 from salt || block-index, then each later U from one digest.
            // Count SHA compression blocks for both HMAC inner and outer hashes and each output
            // block. A long HMAC key is normalized once when the keyed context is initialized.
            let firstInner = try shaCompressionBlocks(messageLength: 64 + saltLength + 4,
                                                     operation: operation, scope: scope)
            let repeatedInner = try shaCompressionBlocks(messageLength: 64 + Int(digestLength),
                                                         operation: operation, scope: scope)
            let outer = try shaCompressionBlocks(messageLength: 64 + Int(digestLength),
                                                 operation: operation, scope: scope)
            let (firstUnits, firstOverflow) = firstInner.addingReportingOverflow(outer)
            let (repeatedUnits, repeatedOverflow) = repeatedInner.addingReportingOverflow(outer)
            let (subsequentRounds, roundsOverflow) = rounds.subtractingReportingOverflow(1)
            let (subsequentUnits, subsequentMultiplyOverflow) = subsequentRounds.multipliedReportingOverflow(by: repeatedUnits)
            let (perBlockUnits, blockAddOverflow) = firstUnits.addingReportingOverflow(subsequentUnits)
            let (derivedUnits, derivedOverflow) = perBlockUnits.multipliedReportingOverflow(by: blocks)
            let passwordHashUnits = passwordLength > 64
                ? try shaCompressionBlocks(messageLength: passwordLength, operation: operation, scope: scope)
                : 0
            let (units, totalOverflow) = derivedUnits.addingReportingOverflow(passwordHashUnits)
            guard !firstOverflow, !repeatedOverflow, !roundsOverflow,
                  !subsequentMultiplyOverflow, !blockAddOverflow, !derivedOverflow, !totalOverflow else {
                throw failure(.invalidInput, operation: operation, scope: scope)
            }
            return PBEPlan(oid: oid, work: units, risks: risks, isRC2: false)
        case OID.pbeSHA1TripleDES, OID.pbeSHA1RC2_40:
            guard params.count == 2, params[0].tag == 0x04 else {
                throw failure(.invalidInput, operation: operation, scope: scope)
            }
            let saltLength = params[0].content.count
            let rounds = try reader.integer(params[1])
            guard (8...64).contains(saltLength), (1...1_200_000).contains(rounds) else {
                throw failure(.invalidInput, operation: operation, scope: scope)
            }
            let pbeBlocks: UInt64 = oid == OID.pbeSHA1TripleDES ? 3 : 2
            let initialBlocks = try pkcs12KDFInitialBlocks(saltLength: saltLength,
                                                           utf8PasswordLength: passwordLength,
                                                           operation: operation, scope: scope)
            let (perDerivation, derivationOverflow) = initialBlocks.addingReportingOverflow(rounds - 1)
            let (units, overflow) = perDerivation.multipliedReportingOverflow(by: pbeBlocks)
            guard !derivationOverflow, !overflow else {
                throw failure(.invalidInput, operation: operation, scope: scope)
            }
            var risks: Set<IdentityImportRisk> = [.sha1Protection]
            if oid == OID.pbeSHA1TripleDES { risks.insert(.tripleDESProtection) }
            else { risks.insert(.rc2_40Protection) }
            return PBEPlan(oid: oid, work: units, risks: risks, isRC2: oid == OID.pbeSHA1RC2_40)
        default:
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
    }

    /// PKCS#12 PBE and MAC KDFs convert UTF-8 passwords to UTF-16BE with a two-byte
    /// terminator. Twice the UTF-8 byte length plus that terminator is a safe upper bound
    /// before the native decoder performs the conversion.
    private static func pkcs12KDFInitialBlocks(
        saltLength: Int,
        utf8PasswordLength: Int,
        operation: OperationIdentity,
        scope: Scope
    ) throws -> UInt64 {
        let (twicePassword, multiplyOverflow) = utf8PasswordLength.multipliedReportingOverflow(by: 2)
        let (passwordWithTerminator, terminatorOverflow) = twicePassword.addingReportingOverflow(2)
        let paddedSaltInput = saltLength == 0 ? 0 : ((saltLength + 63) / 64) * 64
        let paddedPassword = passwordWithTerminator == 0 ? 0 : ((passwordWithTerminator + 63) / 64) * 64
        let (expanded, expandedOverflow) = paddedSaltInput.addingReportingOverflow(paddedPassword)
        let (messageLength, messageOverflow) = 64.addingReportingOverflow(expanded)
        let (paddedMessageLength, paddingOverflow) = messageLength.addingReportingOverflow(9)
        let (withRounding, roundingOverflow) = paddedMessageLength.addingReportingOverflow(63)
        guard !multiplyOverflow, !terminatorOverflow, !expandedOverflow,
              !messageOverflow, !paddingOverflow, !roundingOverflow else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        return UInt64(max(1, withRounding / 64))
    }

    private static func shaCompressionBlocks(
        messageLength: Int,
        operation: OperationIdentity,
        scope: Scope
    ) throws -> UInt64 {
        let (withPadding, paddingOverflow) = messageLength.addingReportingOverflow(9)
        let (withRounding, roundingOverflow) = withPadding.addingReportingOverflow(63)
        guard !paddingOverflow, !roundingOverflow else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        return UInt64(max(1, withRounding / 64))
    }

    private static func processSafeContents(
        _ der: SensitiveBytes,
        readerBudget: DERBudget,
        state: inout P12DecodeState,
        nestedDepth: Int
    ) throws {
        guard nestedDepth <= 4 else { throw failure(.invalidInput, operation: state.operation, scope: state.scope) }
        var reader = DERReader(der.bytes, budget: readerBudget, baseDepth: der.depth)
        defer { reader.clear() }
        guard let root = try reader.singleRoot() else {
            throw failure(.invalidInput, operation: state.operation, scope: state.scope)
        }
        guard root.tag == 0x30 else { throw failure(.invalidInput, operation: state.operation, scope: state.scope) }
        let bags = try reader.children(of: root)
        for bag in bags {
            try state.fence.check()
            state.bagCount += 1
            guard state.bagCount <= 64, bag.tag == 0x30 else {
                throw failure(.invalidInput, operation: state.operation, scope: state.scope)
            }
            let fields = try reader.children(of: bag)
            guard (fields.count == 2 || fields.count == 3), fields[1].tag == 0xa0 else {
                throw failure(.invalidInput, operation: state.operation, scope: state.scope)
            }
            if fields.count == 3 {
                guard fields[2].tag == 0x31 else { throw failure(.invalidInput, operation: state.operation, scope: state.scope) }
                try reader.validateConstructedTree(fields[2])
            }
            let bagOID = try reader.oid(fields[0])
            // SafeBag.bagValue is itself [0] EXPLICIT ANY. The explicit wrapper
            // contains the bag value's SEQUENCE (PrivateKeyInfo, EncryptedPrivateKeyInfo,
            // CertBag, or SafeContents), so unwrap it once here and use that sequence below.
            let value = try reader.singleChild(fields[1], expectedTag: 0x30)
            switch bagOID {
            case OID.keyBag:
                state.risks.insert(.plaintextKeyBag)
                guard state.keyBagCount == 0 else { throw failure(.invalidInput, operation: state.operation, scope: state.scope) }
                state.keyBagCount += 1
                try reader.validatePrivateKeyInfo(value)
                state.privateKeys.append(reader.data(value.whole))
            case OID.shroudedKeyBag:
                guard state.keyBagCount == 0 else { throw failure(.invalidInput, operation: state.operation, scope: state.scope) }
                state.keyBagCount += 1
                let encryptedFields = try reader.children(of: value)
                guard encryptedFields.count == 2, encryptedFields[1].tag == 0x04 else {
                    throw failure(.invalidInput, operation: state.operation, scope: state.scope)
                }
                let plan = try parsePBEAlgorithm(encryptedFields[0], reader: &reader,
                                                 passwordLength: state.password.count,
                                                 operation: state.operation, scope: state.scope)
                try state.work.consume(plan.work, operation: state.operation, scope: state.scope)
                state.risks.formUnion(plan.risks)
                let payload = EncryptedPayload(algorithmDER: reader.data(encryptedFields[0].whole),
                                               ciphertext: reader.data(encryptedFields[1].content), plan: plan,
                                               depth: encryptedFields[1].depth + 1)
                // Count all visible and nested bags before starting a private-key KDF.
                state.encryptedPrivateKey = payload
            case OID.certBag:
                guard state.certificates.count < 9 else {
                    throw failure(.invalidInput, operation: state.operation, scope: state.scope)
                }
                let certFields = try reader.children(of: value)
                guard certFields.count == 2, certFields[1].tag == 0xa0,
                      try reader.oid(certFields[0]) == OID.x509Certificate else {
                    throw failure(.invalidInput, operation: state.operation, scope: state.scope)
                }
                let certBytes = try reader.singleChild(certFields[1], expectedTag: 0x04)
                guard !certBytes.content.isEmpty, certBytes.content.count <= 1_048_576 else {
                    throw failure(.invalidInput, operation: state.operation, scope: state.scope)
                }
                let certificate = reader.data(certBytes.content)
                try reader.validateCertificateDER(certificate, depth: certBytes.depth + 1)
                state.certificates.append(certificate)
            case OID.safeContentsBag:
                var nestedDER = reader.data(value.whole)
                defer { if !nestedDER.isEmpty { nestedDER.resetBytes(in: 0..<nestedDER.count) } }
                let nestedContents = SensitiveBytes(nestedDER, depth: value.depth)
                try processSafeContents(nestedContents, readerBudget: readerBudget,
                                        state: &state, nestedDepth: nestedDepth + 1)
            default:
                throw failure(.invalidInput, operation: state.operation, scope: state.scope)
            }
        }
    }

    private static func decrypt(_ payload: EncryptedPayload, state: inout P12DecodeState) throws -> Data {
        try state.fence.check()
        // CBC plaintext cannot exceed ciphertext. Check the cumulative upper bound before
        // allocating or invoking the native decryptor, including recursively decoded safes.
        let (upperBound, boundOverflow) = state.decodedByteCount.addingReportingOverflow(payload.ciphertext.count)
        guard !boundOverflow, upperBound <= ProtectedIdentityInput.maximumInputBytes else {
            throw failure(.invalidInput, operation: state.operation, scope: state.scope)
        }
        var output: UnsafeMutablePointer<UInt8>?
        var outputLength = 0
        let status = payload.algorithmDER.withUnsafeBytes { algorithm in
            payload.ciphertext.withUnsafeBytes { ciphertext in
                state.password.withUnsafeBytes { password in
                    bystore_pbe_decrypt(
                        algorithm.bindMemory(to: UInt8.self).baseAddress, algorithm.count,
                        ciphertext.bindMemory(to: UInt8.self).baseAddress, ciphertext.count,
                        password.bindMemory(to: UInt8.self).baseAddress, password.count,
                        payload.plan.requiresLegacyAcknowledgement ? 1 : 0,
                        openSSLCheck, Unmanaged.passUnretained(state.fence).toOpaque(),
                        &output, &outputLength
                    )
                }
            }
        }
        guard status == 0, let output, outputLength > 0,
              outputLength <= ProtectedIdentityInput.maximumInputBytes else {
            bystore_p12_clear_free(output, outputLength > 0 ? outputLength : 0)
            throw failure(failureCode(status), operation: state.operation, scope: state.scope)
        }
        defer { bystore_p12_clear_free(output, outputLength) }
        try state.fence.check()
        let (newTotal, overflow) = state.decodedByteCount.addingReportingOverflow(outputLength)
        guard !overflow, newTotal <= ProtectedIdentityInput.maximumInputBytes else {
            throw failure(.invalidInput, operation: state.operation, scope: state.scope)
        }
        state.decodedByteCount = newTotal
        return Data(bytes: output, count: outputLength)
    }

    private static func selectIdentityMaterial(
        privateKey: Data,
        certificates: [Data],
        fence: OperationFence,
        operation: OperationIdentity,
        scope: Scope
    ) throws -> SelectedIdentityMaterial {
        var matches: [Int] = []
        var keyBits: UInt32 = 0
        for (index, certificate) in certificates.enumerated() {
            try fence.check()
            var match: Int32 = 0
            var bits: UInt32 = 0
            var isRSA: Int32 = 0
            let status = privateKey.withUnsafeBytes { key in
                certificate.withUnsafeBytes { cert in
                    bystore_pkcs8_matches_certificate(
                        key.bindMemory(to: UInt8.self).baseAddress, key.count,
                        cert.bindMemory(to: UInt8.self).baseAddress, cert.count,
                        &match, &bits, &isRSA, openSSLCheck, Unmanaged.passUnretained(fence).toOpaque()
                    )
                }
            }
            try fence.check()
            guard status == 0, isRSA == 1, (2048...8192).contains(bits) else {
                throw failure(.invalidInput, operation: operation, scope: scope)
            }
            if match == 1 { matches.append(index); keyBits = bits }
        }
        guard matches.count == 1 else { throw failure(.invalidInput, operation: operation, scope: scope) }
        _ = keyBits
        let leafIndex = matches[0]
        let leaf = certificates[leafIndex]
        var unused = Set(certificates.indices.filter { $0 != leafIndex })
        var chain: [Data] = []
        var current = leaf
        while !unused.isEmpty {
            try fence.check()
            let parents = try unused.sorted().filter { try certificateIssues(certificates[$0], child: current,
                                                                             fence: fence, operation: operation, scope: scope) }
            if parents.isEmpty {
                guard unused.isEmpty else { throw failure(.invalidInput, operation: operation, scope: scope) }
                break
            }
            guard parents.count == 1, let parentIndex = parents.first else {
                throw failure(.invalidInput, operation: operation, scope: scope)
            }
            let issuer = certificates[parentIndex]
            chain.append(issuer)
            unused.remove(parentIndex)
            current = issuer
            guard chain.count <= 8 else { throw failure(.invalidInput, operation: operation, scope: scope) }
        }
        let issuer = chain.first
        let intermediates = chain.count > 1 ? Array(chain.dropFirst()) : []
        var certificateDigest = [UInt8](repeating: 0, count: 32)
        var publicKeyDigest = [UInt8](repeating: 0, count: 32)
        var notBefore: Int64 = 0
        var notAfter: Int64 = 0
        var leafKeyBits: UInt32 = 0
        var isRSA: Int32 = 0
        let metadataStatus = leaf.withUnsafeBytes { bytes in
            bystore_certificate_metadata(
                bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                &certificateDigest, &publicKeyDigest, &notBefore, &notAfter, &leafKeyBits, &isRSA,
                openSSLCheck, Unmanaged.passUnretained(fence).toOpaque()
            )
        }
        try fence.check()
        guard metadataStatus == 0, isRSA == 1, (2048...8192).contains(leafKeyBits),
              notBefore < notAfter else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        let expectedCertificateDigest = Array(SHA256.hash(data: leaf))
        guard certificateDigest == expectedCertificateDigest else {
            throw failure(.integrityFailure, operation: operation, scope: scope)
        }
        try fence.check()
        return SelectedIdentityMaterial(
            leaf: leaf,
            issuer: issuer,
            chain: intermediates,
            publicKeyDigest: Data(publicKeyDigest),
            notBefore: notBefore,
            notAfter: notAfter
        )
    }

    private static func certificateIssues(
        _ issuer: Data,
        child: Data,
        fence: OperationFence,
        operation: OperationIdentity,
        scope: Scope
    ) throws -> Bool {
        try fence.check()
        var result: Int32 = 0
        let status = issuer.withUnsafeBytes { issuerBytes in
            child.withUnsafeBytes { childBytes in
                bystore_certificate_issues(
                    issuerBytes.bindMemory(to: UInt8.self).baseAddress, issuerBytes.count,
                    childBytes.bindMemory(to: UInt8.self).baseAddress, childBytes.count,
                    &result, openSSLCheck, Unmanaged.passUnretained(fence).toOpaque()
                )
            }
        }
        try fence.check()
        guard status == 0 else { throw failure(.invalidInput, operation: operation, scope: scope) }
        return result == 1
    }

    private static func read(
        _ input: SecretInput,
        using authorization: VaultScope,
        access: any VaultSecretInputAccess,
        maximumBytes: Int,
        now: MonotonicInstant,
        operation: OperationIdentity,
        scope: Scope
    ) throws -> Data {
        var value = Data()
        try access.withSecretInput(input, authorization: authorization, at: now) { bytes, binding in
            guard binding.issuer == input.issuer, !bytes.isEmpty,
                  bytes.count <= maximumBytes,
                  let baseAddress = bytes.baseAddress else {
                throw failure(.invalidInput, operation: operation, scope: scope)
            }
            value = Data(bytes: baseAddress, count: bytes.count)
        }
        return value
    }

    private static func validatePassword(_ password: Data, operation: OperationIdentity, scope: Scope) throws {
        guard password.count <= 256, !password.contains(0),
              String(data: password, encoding: .utf8) != nil else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
    }

    private static func failureCode(_ status: Int32) -> FailureCode {
        switch status {
        case 2: .integrityFailure
        case 4: .cancelled
        case 5: .deadlineExceeded
        case 3, 6: .unavailable
        default: .invalidInput
        }
    }

    private static func failure(_ code: FailureCode, operation: OperationIdentity, scope: Scope) -> Failure {
        let cancellation = code == .cancelled
        let integrity = code == .integrityFailure
        return Failure(
            classification: FailureClassification(
                domain: cancellation ? .cancellation : (integrity ? .security : .security),
                code: code,
                phase: cancellation ? .observing : .validating,
                retry: code == .staleGeneration || cancellation ? .newAttempt : .never,
                effectCertainty: cancellation ? .cancelled : .unavailable,
                recoveryAction: cancellation ? .startNewAttempt : .none
            ),
            operationID: operation.operationID,
            attemptID: operation.attemptID,
            scope: scope
        )
    }

    private static func supportedIdentityScope(_ scope: Scope, generations: ContextGenerations) -> Bool {
        scope.accountID != nil && scope.teamID != nil && scope.deviceID == nil
            && scope.appID == nil && scope.sourceID == nil
            && generations.account != nil && generations.team != nil
            && generations.session == nil && generations.device == nil && generations.pairing == nil
    }

    private static var now: MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }

    private static func certificateInputID(_ candidateID: UUID) -> UUID {
        let bytes = Data("bystore-p12-cert|\(candidateID.uuidString)".utf8)
        let digest = Array(SHA256.hash(data: bytes).prefix(16))
        return UUID(uuid: (
            digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]
        ))
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xff)); data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 8) & 0xff)); data.append(UInt8(value & 0xff))
    }

    private static let openSSLCheck: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { raw in
        guard let raw else { return 3 }
        let fence = Unmanaged<OperationFence>.fromOpaque(raw).takeUnretainedValue()
        switch fence.status() {
        case 0: return 0
        case 4: return 1
        case 5: return 2
        default: return 3
        }
    }
}

private struct SelectedIdentityMaterial {
    let leaf: Data
    let issuer: Data?
    let chain: [Data]
    let publicKeyDigest: Data
    let notBefore: Int64
    let notAfter: Int64
}

private final class OperationFence: @unchecked Sendable {
    let deadline: MonotonicDeadline
    let operation: OperationIdentity
    let scope: Scope
    init(deadline: MonotonicDeadline, operation: OperationIdentity, scope: Scope) {
        self.deadline = deadline; self.operation = operation; self.scope = scope
    }
    func status() -> Int32 {
        if Task.isCancelled { return 4 }
        if deadline.isExpired(at: MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)) { return 5 }
        return 0
    }
    func check() throws {
        switch status() {
        case 0: return
        case 4: throw Failure(classification: FailureClassification(domain: .cancellation, code: .cancelled,
                            phase: .observing, retry: .newAttempt, effectCertainty: .cancelled,
                            recoveryAction: .startNewAttempt), operationID: operation.operationID,
                            attemptID: operation.attemptID, scope: scope)
        default: throw Failure(classification: FailureClassification(domain: .security, code: .deadlineExceeded,
                            phase: .validating, retry: .never, effectCertainty: .unavailable,
                            recoveryAction: .none), operationID: operation.operationID,
                            attemptID: operation.attemptID, scope: scope)
        }
    }
}

private struct PBEPlan {
    let oid: String
    let work: UInt64
    let risks: Set<IdentityImportRisk>
    let isRC2: Bool
    var requiresLegacyAcknowledgement: Bool {
        risks.contains(.aes128Protection) || risks.contains(.sha1Protection)
            || risks.contains(.tripleDESProtection) || risks.contains(.rc2_40Protection)
    }
}

private struct EncryptedPayload {
    let algorithmDER: Data
    let ciphertext: Data
    let plan: PBEPlan
    let depth: Int
}

private enum SafeContentEntry {
    case plain(SensitiveBytes)
    case encrypted(EncryptedPayload)
}

private enum ParsedContentInfo {
    case data(SensitiveBytes)
}

/// Private key-bearing cleartext is held in an explicitly wipeable owner buffer. It is not a
/// Domain value and never crosses the synchronous decoder/staging boundary.
private final class SensitiveBytes {
    private var storage: Data
    var bytes: Data { storage }
    let depth: Int

    init(_ bytes: Data, depth: Int) { storage = bytes; self.depth = depth }

    func clear() {
        if !storage.isEmpty { storage.resetBytes(in: 0..<storage.count) }
        storage.removeAll(keepingCapacity: false)
    }

    deinit { clear() }
}

private struct ParsedMacData {
    let work: UInt64
    let risks: Set<IdentityImportRisk>
    let digestOID: String
    let digest: Data
    let salt: Data
    let iterations: UInt64
}

private struct DecodedP12 {
    var privateKeyDER: Data
    let certificates: [Data]
    let risks: Set<IdentityImportRisk>

    mutating func clearPrivateKey() {
        if !privateKeyDER.isEmpty { privateKeyDER.resetBytes(in: 0..<privateKeyDER.count) }
        privateKeyDER.removeAll(keepingCapacity: false)
    }
}

private struct P12DecodeState {
    var work = KDFWorkBudget()
    let budget: DERBudget
    let operation: OperationIdentity
    let scope: Scope
    var password: Data
    let fence: OperationFence
    var risks: Set<IdentityImportRisk> = []
    var privateKeys: [Data] = []
    var keyBagCount = 0
    var encryptedPrivateKey: EncryptedPayload?
    var certificates: [Data] = []
    var bagCount = 0
    var decodedByteCount = 0

    init(budget: DERBudget, operation: OperationIdentity, scope: Scope, password: Data, fence: OperationFence) {
        self.budget = budget; self.operation = operation; self.scope = scope
        self.password = password; self.fence = fence
    }
    mutating func clearPrivateKeys() {
        for index in privateKeys.indices where !privateKeys[index].isEmpty {
            privateKeys[index].resetBytes(in: 0..<privateKeys[index].count)
        }
        privateKeys.removeAll(keepingCapacity: false)
        if !password.isEmpty { password.resetBytes(in: 0..<password.count) }
        password.removeAll(keepingCapacity: false)
    }
    mutating func finish() throws -> DecodedP12 {
        let privateKey = privateKeys.removeFirst()
        try fence.check()
        return DecodedP12(privateKeyDER: privateKey, certificates: certificates, risks: risks)
    }
}

struct KDFWorkBudget {
    private(set) var units: UInt64 = 0
    static let maximumUnits: UInt64 = 12_000_000
    mutating func add(_ amount: UInt64, operation: OperationIdentity, scope: Scope) throws {
        let (total, overflow) = units.addingReportingOverflow(amount)
        guard !overflow, total <= Self.maximumUnits else {
            throw Failure(classification: FailureClassification(domain: .security, code: .invalidInput,
                        phase: .validating, retry: .never, effectCertainty: .unavailable,
                        recoveryAction: .none), operationID: operation.operationID,
                        attemptID: operation.attemptID, scope: scope)
        }
        units = total
    }
    mutating func consume(_ amount: UInt64, operation: OperationIdentity, scope: Scope) throws {
        try add(amount, operation: operation, scope: scope)
    }
}

private final class DERBudget {
    var elements = 0
    let maximumElements = 8_192
}

private struct DERElement {
    let tag: UInt8
    let whole: Range<Int>
    let content: Range<Int>
    let depth: Int
}

private struct DERReader {
    private var bytes: [UInt8]
    private let budget: DERBudget
    private let baseDepth: Int
    private var countedOffsets: Set<Int> = []
    init(_ data: Data, budget: DERBudget = DERBudget(), baseDepth: Int = 0) {
        bytes = Array(data); self.budget = budget; self.baseDepth = baseDepth
    }

    mutating func clear() {
        bytes.withUnsafeMutableBufferPointer { buffer in
            for index in buffer.indices { buffer[index] = 0 }
        }
        bytes.removeAll(keepingCapacity: false)
    }

    func data(_ range: Range<Int>) -> Data { Data(bytes[range]) }

    mutating func singleRoot(maximumElements: Int = 8_192) throws -> DERElement? {
        guard !bytes.isEmpty else { return nil }
        let root = try element(at: 0, limit: bytes.count, depth: baseDepth)
        guard root.whole.upperBound == bytes.count, budget.elements <= maximumElements else { return nil }
        return root
    }

    mutating func element(at offset: Int, limit: Int, depth: Int) throws -> DERElement {
        guard depth <= 32, offset >= 0, offset < limit, limit <= bytes.count else { throw DERError.invalid }
        let tag = bytes[offset]
        guard tag & 0x1f != 0x1f else { throw DERError.invalid } // High-tag form is outside this schema.
        guard offset + 1 < limit else { throw DERError.invalid }
        var cursor = offset + 1
        let first = bytes[cursor]; cursor += 1
        let length: UInt64
        if first & 0x80 == 0 {
            length = UInt64(first)
        } else {
            let byteCount = Int(first & 0x7f)
            guard byteCount > 0, byteCount <= 4, cursor + byteCount <= limit,
                  bytes[cursor] != 0 else { throw DERError.invalid }
            var parsed: UInt64 = 0
            for _ in 0..<byteCount {
                let (shifted, overflow) = parsed.multipliedReportingOverflow(by: 256)
                let (next, addOverflow) = shifted.addingReportingOverflow(UInt64(bytes[cursor]))
                guard !overflow, !addOverflow else { throw DERError.invalid }
                parsed = next; cursor += 1
            }
            guard parsed >= 128 else { throw DERError.invalid }
            length = parsed
        }
        guard length <= UInt64(ProtectedIdentityInput.maximumInputBytes),
              length <= UInt64(Int.max) else { throw DERError.invalid }
        let contentStart = cursor
        let (contentEnd, overflow) = contentStart.addingReportingOverflow(Int(length))
        guard !overflow, contentEnd <= limit else { throw DERError.invalid }
        // Schema checks revisit fields; count each encoded TLV once, not once per visit.
        if countedOffsets.insert(offset).inserted {
            budget.elements += 1
            guard budget.elements <= budget.maximumElements else { throw DERError.invalid }
        }
        return DERElement(tag: tag, whole: offset..<contentEnd, content: contentStart..<contentEnd, depth: depth)
    }

    mutating func children(of parent: DERElement) throws -> [DERElement] {
        guard parent.tag & 0x20 != 0 else { throw DERError.invalid }
        var result: [DERElement] = []
        var cursor = parent.content.lowerBound
        while cursor < parent.content.upperBound {
            let child = try element(at: cursor, limit: parent.content.upperBound, depth: parent.depth + 1)
            result.append(child)
            cursor = child.whole.upperBound
            guard result.count <= budget.maximumElements else { throw DERError.invalid }
        }
        guard cursor == parent.content.upperBound else { throw DERError.invalid }
        return result
    }

    mutating func singleChild(_ parent: DERElement, expectedTag: UInt8) throws -> DERElement {
        let children = try self.children(of: parent)
        guard children.count == 1, children[0].tag == expectedTag else { throw DERError.invalid }
        return children[0]
    }

    mutating func integer(_ element: DERElement) throws -> UInt64 {
        guard element.tag == 0x02, !element.content.isEmpty, element.content.count <= 9 else { throw DERError.invalid }
        let bytes = self.data(element.content)
        guard bytes[bytes.startIndex] & 0x80 == 0,
              !(bytes.count > 1 && bytes[bytes.startIndex] == 0 && bytes[bytes.startIndex + 1] & 0x80 == 0) else {
            throw DERError.invalid
        }
        var value: UInt64 = 0
        for byte in bytes {
            let (shifted, overflow) = value.multipliedReportingOverflow(by: 256)
            let (next, addOverflow) = shifted.addingReportingOverflow(UInt64(byte))
            guard !overflow, !addOverflow else { throw DERError.invalid }
            value = next
        }
        return value
    }

    mutating func oid(_ element: DERElement) throws -> String {
        guard element.tag == 0x06, !element.content.isEmpty else { throw DERError.invalid }
        // Validate the encoding in place. No supported algorithm OID is longer than 16
        // bytes; unknown long OIDs need no string or component-array materialization.
        var continuing = false
        for index in element.content {
            let byte = bytes[index]
            if !continuing && byte == 0x80 { throw DERError.invalid }
            continuing = byte & 0x80 != 0
        }
        guard !continuing else { throw DERError.invalid }
        guard element.content.count <= 16 else { return "" }
        let bytes = self.data(element.content)
        var components: [UInt64] = []
        var current: UInt64 = 0
        var inComponent = false
        for byte in bytes {
            if !inComponent && byte == 0x80 { throw DERError.invalid }
            let (shifted, overflow) = current.multipliedReportingOverflow(by: 128)
            let (next, addOverflow) = shifted.addingReportingOverflow(UInt64(byte & 0x7f))
            guard !overflow, !addOverflow else { return "" }
            current = next; inComponent = true
            if byte & 0x80 == 0 {
                components.append(current); current = 0; inComponent = false
            }
        }
        guard !inComponent, let first = components.first else { throw DERError.invalid }
        let firstArc = min(first / 40, 2)
        let secondArc = first - (firstArc == 2 ? 80 : firstArc * 40)
        return ([firstArc, secondArc] + components.dropFirst()).map(String.init).joined(separator: ".")
    }

    mutating func validateConstructedTree(_ element: DERElement) throws {
        if element.tag & 0x20 != 0 {
            let children = try children(of: element)
            if element.tag == 0x31 {
                var previous: Data?
                for child in children {
                    let encoded = data(child.whole)
                    if let previous, encoded.lexicographicallyPrecedes(previous) { throw DERError.invalid }
                    previous = encoded
                }
            }
            for child in children { try validateConstructedTree(child) }
        }
        if element.tag == 0x02 {
            let value = data(element.content)
            guard !value.isEmpty else { throw DERError.invalid }
            if value.count > 1 {
                let first = value[value.startIndex], second = value[value.startIndex + 1]
                guard !(first == 0 && second & 0x80 == 0),
                      !(first == 0xff && second & 0x80 != 0) else { throw DERError.invalid }
            }
        }
        if element.tag == 0x06 { _ = try oid(element) }
        if element.tag == 0x05 && !element.content.isEmpty { throw DERError.invalid }
        if element.tag == 0x01 {
            let value = data(element.content)
            guard value.count == 1, value.first == 0x00 || value.first == 0xff else { throw DERError.invalid }
        }
        if element.tag == 0x03 {
            let value = data(element.content)
            guard let unusedBits = value.first, unusedBits <= 7,
                  value.count > 1 || unusedBits == 0 else { throw DERError.invalid }
            if unusedBits > 0, let last = value.last,
               last & UInt8((1 << unusedBits) - 1) != 0 { throw DERError.invalid }
        }
    }

    mutating func validatePrivateKeyDER(_ data: Data, depth: Int) throws {
        guard !data.isEmpty, data.count <= 64 * 1024 else { throw DERError.invalid }
        var nested = DERReader(data, budget: budget, baseDepth: depth)
        defer { nested.clear() }
        guard let root = try nested.singleRoot() else { throw DERError.invalid }
        try nested.validatePrivateKeyInfo(root)
    }

    mutating func validatePrivateKeyInfo(_ root: DERElement) throws {
        guard root.tag == 0x30, root.whole.count <= 64 * 1024 else { throw DERError.invalid }
        try validateConstructedTree(root)
        let fields = try children(of: root)
        guard fields.count == 3 || fields.count == 4,
              try integer(fields[0]) == 0, fields[1].tag == 0x30, fields[2].tag == 0x04,
              fields.count == 3 || fields[3].tag == 0xa0 else { throw DERError.invalid }
        let algorithm = try children(of: fields[1])
        guard algorithm.count == 2, try oid(algorithm[0]) == OID.rsaEncryption,
              algorithm[1].tag == 0x05, algorithm[1].content.isEmpty else { throw DERError.invalid }
        var rsa = DERReader(data(fields[2].content), budget: budget, baseDepth: fields[2].depth + 1)
        defer { rsa.clear() }
        guard let sequence = try rsa.singleRoot(), sequence.tag == 0x30 else { throw DERError.invalid }
        try rsa.validateConstructedTree(sequence)
        let components = try rsa.children(of: sequence)
        // OpenSSL checks the mathematical relations, including any additional CRT primes.
        guard components.count == 9 || components.count == 10,
              try rsa.integer(components[0]) == (components.count == 9 ? 0 : 1),
              components.dropFirst().prefix(8).allSatisfy({
                  $0.tag == 0x02 && !$0.content.isEmpty && $0.content.count <= 1_025
              }) else { throw DERError.invalid }
        if components.count == 10 {
            let other = try rsa.children(of: components[9])
            guard !other.isEmpty else { throw DERError.invalid }
            for prime in other {
                let values = try rsa.children(of: prime)
                guard values.count == 3, values.allSatisfy({
                    $0.tag == 0x02 && !$0.content.isEmpty && $0.content.count <= 1_025
                }) else { throw DERError.invalid }
            }
        }
    }

    mutating func validateCertificateDER(_ data: Data, depth: Int) throws {
        var cert = DERReader(data, budget: budget, baseDepth: depth)
        defer { cert.clear() }
        guard let root = try cert.singleRoot(), root.tag == 0x30 else { throw DERError.invalid }
        try cert.validateConstructedTree(root)
        let outer = try cert.children(of: root)
        guard outer.count == 3, outer[0].tag == 0x30 else { throw DERError.invalid }
        let tbs = try cert.children(of: outer[0])
        let start = tbs.first?.tag == 0xa0 ? 1 : 0
        guard tbs.count >= start + 6, tbs[start + 5].tag == 0x30 else { throw DERError.invalid }
        let spki = try cert.children(of: tbs[start + 5])
        guard spki.count == 2, spki[0].tag == 0x30, spki[1].tag == 0x03 else { throw DERError.invalid }
        let algorithm = try cert.children(of: spki[0])
        guard let algorithmOID = algorithm.first else { throw DERError.invalid }
        if try cert.oid(algorithmOID) == OID.rsaEncryption {
            let bits = cert.data(spki[1].content)
            guard bits.first == 0, bits.count > 1 else { throw DERError.invalid }
            var rsa = DERReader(Data(bits.dropFirst()), budget: budget, baseDepth: spki[1].depth + 1)
            defer { rsa.clear() }
            guard let root = try rsa.singleRoot(), root.tag == 0x30 else { throw DERError.invalid }
            try rsa.validateConstructedTree(root)
            let fields = try rsa.children(of: root)
            guard fields.count == 2, fields.allSatisfy({ $0.tag == 0x02 && $0.content.count <= 1_025 }) else {
                throw DERError.invalid
            }
        }
        for field in tbs.dropFirst(start + 6) where field.tag == 0xa3 {
            let extensions = try cert.singleChild(field, expectedTag: 0x30)
            for ext in try cert.children(of: extensions) {
                let fields = try cert.children(of: ext)
                guard fields.count == 2 || fields.count == 3,
                      let value = fields.last, value.tag == 0x04 else { throw DERError.invalid }
                var inner = DERReader(cert.data(value.content), budget: budget, baseDepth: value.depth + 1)
                defer { inner.clear() }
                guard let root = try inner.singleRoot() else { throw DERError.invalid }
                try inner.validateConstructedTree(root)
            }
        }
    }
}

private enum DERError: Error { case invalid }

private enum OID {
    static let rsaEncryption = "1.2.840.113549.1.1.1"
    static let pkcs7Data = "1.2.840.113549.1.7.1"
    static let pkcs7EncryptedData = "1.2.840.113549.1.7.6"
    static let pbes2 = "1.2.840.113549.1.5.13"
    static let pbkdf2 = "1.2.840.113549.1.5.12"
    static let aes128CBC = "2.16.840.1.101.3.4.1.2"
    static let aes256CBC = "2.16.840.1.101.3.4.1.42"
    static let hmacSHA1 = "1.2.840.113549.2.7"
    static let hmacSHA256 = "1.2.840.113549.2.9"
    static let sha1 = "1.3.14.3.2.26"
    static let sha256 = "2.16.840.1.101.3.4.2.1"
    static let pbeSHA1TripleDES = "1.2.840.113549.1.12.1.3"
    static let pbeSHA1RC2_40 = "1.2.840.113549.1.12.1.6"
    static let keyBag = "1.2.840.113549.1.12.10.1.1"
    static let shroudedKeyBag = "1.2.840.113549.1.12.10.1.2"
    static let certBag = "1.2.840.113549.1.12.10.1.3"
    static let safeContentsBag = "1.2.840.113549.1.12.10.1.6"
    static let x509Certificate = "1.2.840.113549.1.9.22.1"
}
