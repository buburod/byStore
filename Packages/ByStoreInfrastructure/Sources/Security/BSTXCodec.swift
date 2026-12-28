import ByStoreDomain
import CommonCrypto
import CryptoKit
import Foundation
import OpenSSLShim
import Security

/// The authenticated BSTX v1 envelope and portable payloads. Decoded values are candidates.
/// Live scope validation, admission and handoff remain with the originating owner.
enum BSTXCodec {
    enum Kind: UInt8, CaseIterable, Sendable {
        case identity = 1
        case account = 2
        case backupKeyMetadata = 3
        case pairing = 4

        var maximumCiphertextBytes: Int {
            switch self {
            case .identity, .account, .backupKeyMetadata: 64 * 1_024 * 1_024
            case .pairing: 1_024 * 1_024
            }
        }
    }

    static let headerBytes = 47
    static let tagBytes = 16
    static let maximumPasswordBytes = 1_024
    static let exportIterations: UInt32 = 600_000
    static let importIterations: ClosedRange<UInt32> = 100_000...2_000_000

    private static let magic: [UInt8] = [0x42, 0x53, 0x54, 0x58]
    private static let version: UInt16 = 1
    private static let saltBytes = 16
    private static let nonceBytes = 12
    private static let keyBytes = 32

    struct Context: Sendable, CustomDebugStringConvertible {
        let operation: OperationIdentity
        let scope: Scope
        let deadline: MonotonicDeadline
        let clock: any MonotonicClock

        var debugDescription: String { "BSTXCodec.Context(<redacted>)" }

        fileprivate func check() throws {
            if Task.isCancelled { throw failure(.cancelled, phase: .validating) }
            guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, phase: .validating) }
        }

        fileprivate func failure(_ code: FailureCode, phase: FailurePhase) -> Failure {
            let domain: FailureDomain = code == .cancelled || code == .deadlineExceeded ? .cancellation : .security
            return Failure(classification: .init(domain: domain, code: code, phase: phase, retry: .never,
                        effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
                        operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
        }
    }

    /// The caller supplies owner-held, already admitted payload bytes and a scoped passphrase.
    /// The only output is the authenticated envelope.
    static func seal(_ plaintext: Data, kind: Kind, passwordUTF8: Data, context: Context) throws -> Data {
        try context.check()
        guard plaintext.count <= kind.maximumCiphertextBytes else {
            throw context.failure(.invalidInput, phase: .validating)
        }
        try validatePassword(passwordUTF8, context: context)
        let salt = try randomBytes(count: saltBytes, context: context)
        let nonceData = try randomBytes(count: nonceBytes, context: context)
        var header = Data(magic)
        append(version, to: &header)
        header.append(kind.rawValue)
        append(exportIterations, to: &header)
        header.append(salt)
        header.append(nonceData)
        append(UInt64(plaintext.count), to: &header)

        let key = try deriveKey(passwordUTF8, salt: salt, iterations: exportIterations, context: context)
        let box: AES.GCM.SealedBox
        do {
            box = try AES.GCM.seal(plaintext, using: key, nonce: AES.GCM.Nonce(data: nonceData), authenticating: header)
        } catch {
            throw context.failure(.backendFailure, phase: .packaged)
        }
        try context.check()
        var envelope = header
        envelope.reserveCapacity(headerBytes + plaintext.count + tagBytes)
        envelope.append(box.ciphertext)
        envelope.append(box.tag)
        try context.check()
        return envelope
    }

    /// Authenticates the exact header and ciphertext before any owner decoder receives bytes.
    /// An expected kind is mandatory, including when a caller has already inspected metadata.
    static func open(_ envelope: Data, expectedKind: Kind, passwordUTF8: Data, context: Context) throws -> Data {
        try context.check()
        let parsed = try parse(envelope, kind: expectedKind, context: context)
        try validatePassword(passwordUTF8, context: context)
        let key = try deriveKey(passwordUTF8, salt: parsed.salt, iterations: parsed.iterations, context: context)
        let ciphertextStart = envelope.index(envelope.startIndex, offsetBy: headerBytes)
        let tagStart = envelope.index(ciphertextStart, offsetBy: parsed.ciphertextBytes)
        var plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: parsed.nonce),
                                           ciphertext: envelope[ciphertextStart..<tagStart], tag: envelope.suffix(tagBytes))
            plaintext = try AES.GCM.open(box, using: key, authenticating: parsed.header)
        } catch {
            throw context.failure(.integrityFailure, phase: .validating)
        }
        do {
            try context.check()
        } catch {
            plaintext.resetBytes(in: 0..<plaintext.count)
            throw error
        }
        return plaintext
    }

    private struct Header {
        let header: Data
        let iterations: UInt32
        let salt: Data
        let nonce: Data
        let ciphertextBytes: Int
    }

    private static func parse(_ envelope: Data, kind: Kind, context: Context) throws -> Header {
        let overhead = headerBytes + tagBytes
        guard (overhead...(kind.maximumCiphertextBytes + overhead)).contains(envelope.count) else {
            throw context.failure(.invalidInput, phase: .validating)
        }
        let bytes = Array(envelope.prefix(headerBytes))
        guard bytes[0..<4].elementsEqual(magic), read(UInt16.self, from: bytes[4..<6]) == version,
              bytes[6] == kind.rawValue else { throw context.failure(.invalidInput, phase: .validating) }
        let iterations = read(UInt32.self, from: bytes[7..<11])
        let ciphertextBytes = read(UInt64.self, from: bytes[39..<47])
        guard importIterations.contains(iterations), ciphertextBytes == UInt64(envelope.count - overhead) else {
            throw context.failure(.invalidInput, phase: .validating)
        }
        return Header(header: Data(bytes), iterations: iterations, salt: Data(bytes[11..<27]),
                      nonce: Data(bytes[27..<39]), ciphertextBytes: Int(ciphertextBytes))
    }

    private static func validatePassword(_ password: Data, context: Context) throws {
        guard (1...maximumPasswordBytes).contains(password.count), String(bytes: password, encoding: .utf8) != nil else {
            throw context.failure(.invalidInput, phase: .validating)
        }
    }

    private static func deriveKey(_ password: Data, salt: Data, iterations: UInt32,
                                  context: Context) throws -> SymmetricKey {
        try context.check()
        var key = Data(count: keyBytes)
        defer { key.resetBytes(in: 0..<keyBytes) }
        let result = key.withUnsafeMutableBytes { destination in
            password.withUnsafeBytes { passphrase in
                salt.withUnsafeBytes { saltBuffer in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), passphrase.bindMemory(to: Int8.self).baseAddress,
                                        password.count, saltBuffer.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations,
                                        destination.bindMemory(to: UInt8.self).baseAddress, keyBytes)
                }
            }
        }
        try context.check()
        guard result == kCCSuccess else { throw context.failure(.backendFailure, phase: .validating) }
        return SymmetricKey(data: key)
    }

    private static func randomBytes(count: Int, context: Context) throws -> Data {
        var bytes = Data(count: count)
        let result = bytes.withUnsafeMutableBytes { buffer in
            guard let pointer = buffer.baseAddress else { return errSecAllocate }
            return SecRandomCopyBytes(kSecRandomDefault, count, pointer)
        }
        guard result == errSecSuccess else { throw context.failure(.backendFailure, phase: .packaged) }
        return bytes
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var encoded = value.bigEndian
        withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
    }

    private static func read<T: FixedWidthInteger>(_ type: T.Type, from bytes: ArraySlice<UInt8>) -> T {
        bytes.reduce(0) { ($0 << 8) | T($1) }
    }
}

extension BSTXCodec {
    struct LegacyAccountPayload: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let email: AccountEmailLocator
        let applePassword: String?
        let certificateData: Data
        let certificatePassword: String?
        let adiIdentifier: String
        let adiBlob: String

        var description: String { "Legacy SideStore account payload (<redacted>)" }
        var debugDescription: String { description }
    }

    /// Explicit compatibility import for a user-selected SideStore account file.
    /// The enclosing protection is authenticated before an owner sees any field.
    static func openLegacyAccount(
        _ envelope: Data, passwordUTF8: Data, context: Context
    ) throws -> LegacyAccountPayload {
        try context.check()
        let overhead = saltBytes + nonceBytes + tagBytes
        guard envelope.count > overhead, envelope.count <= Kind.account.maximumCiphertextBytes else {
            throw context.failure(.invalidInput, phase: .validating)
        }
        try validatePassword(passwordUTF8, context: context)
        let key = try deriveKey(passwordUTF8, salt: Data(envelope.prefix(saltBytes)), iterations: 10_000, context: context)
        var plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(combined: envelope.dropFirst(saltBytes))
            plaintext = try AES.GCM.open(box, using: key)
        } catch {
            throw context.failure(.integrityFailure, phase: .validating)
        }
        defer { plaintext.resetBytes(in: plaintext.startIndex..<plaintext.endIndex) }
        do {
            try context.check()
            let fields = try plaintext.withUnsafeBytes { bytes in
                var parser = BSTXJSONParser(bytes: bytes.bindMemory(to: UInt8.self), context: context, legacyAccount: true)
                return try parser.parse()
            }
            let result = try legacyAccount(fields, context: context)
            try context.check()
            return result
        } catch let failure as Failure where failure.code == .cancelled || failure.code == .deadlineExceeded {
            throw failure
        } catch {
            throw context.failure(.invalidInput, phase: .validating)
        }
    }

    private static func legacyAccount(_ fields: BSTXJSONObject, context: Context) throws -> LegacyAccountPayload {
        let supported: Set<String> = ["version", "email", "password", "certificateData", "cert",
            "certType", "certificatePassword", "certpass", "anisetteIdentifier", "local_user", "anisetteAdiBlob", "adiPB"]
        guard Set(fields.fields.keys).isSubset(of: supported),
              ["1.0", "2.0"].contains(try fields.legacyText("version") ?? "1.0") else { throw BSTXJSONError.invalid }
        let locator = try AccountEmailLocator(rawValue: fields.string("email"))
        let password = try fields.legacyText("password").flatMap { $0.isEmpty ? nil : $0 }
        if let password { try validateApplePassword(password, context: context) }
        let certificateKey = try fields.legacyAlias("certificateData", "cert")
        let certificate = try fields.binary(certificateKey, maximum: Kind.identity.maximumCiphertextBytes)
        let currentPassword = try fields.legacyText("certificatePassword")
        let priorPassword = try fields.legacyText("certpass")
        let certificatePassword: String?
        switch try fields.legacyText("certType") {
        case "encrypted":
            guard let currentPassword,
                  priorPassword == nil || priorPassword == currentPassword else { throw BSTXJSONError.invalid }
            certificatePassword = currentPassword
        case "unencrypted":
            guard currentPassword?.isEmpty != false, priorPassword?.isEmpty != false else { throw BSTXJSONError.invalid }
            certificatePassword = nil
        case nil:
            guard let priorPassword, currentPassword == nil || currentPassword == priorPassword else {
                throw BSTXJSONError.invalid
            }
            certificatePassword = priorPassword.isEmpty ? nil : priorPassword
        default: throw BSTXJSONError.invalid
        }
        let identifier = try fields.string(fields.legacyAlias("anisetteIdentifier", "local_user"))
        let blob = try fields.string(fields.legacyAlias("anisetteAdiBlob", "adiPB"))
        guard isOpaqueIdentifier(identifier), (1...ScopedVault.maximumSecretBytes).contains(blob.utf8.count),
              (certificatePassword?.utf8.count ?? 0) <= ScopedVault.maximumSecretBytes else { throw BSTXJSONError.invalid }
        return LegacyAccountPayload(email: locator, applePassword: password, certificateData: certificate,
                                    certificatePassword: certificatePassword, adiIdentifier: identifier, adiBlob: blob)
    }

    struct IdentityPayload: Sendable, CustomDebugStringConvertible {
        let certificateDER: Data
        let privateKeyPKCS8: Data
        let publicKey: PublicKeyFingerprint

        var debugDescription: String { "BSTX identity payload (<redacted>)" }
    }

    struct ADIState: Sendable, CustomDebugStringConvertible {
        let identifier: String
        let blob: Data

        var debugDescription: String { "BSTX ADI state (<redacted>)" }
    }

    struct ProviderState: Sendable, CustomDebugStringConvertible {
        let providerID: ProviderID
        let mode: AnisetteProviderMode
        let endpoint: ProviderEndpoint?
        let adiState: ADIState?

        var debugDescription: String { "BSTX provider state (<redacted>)" }
    }

    struct AccountPayload: Sendable, CustomDebugStringConvertible {
        let email: AccountEmailLocator
        let applePassword: String?
        let identity: IdentityPayload?
        let providerState: ProviderState?

        var debugDescription: String { "BSTX account payload (<redacted>)" }
    }

    struct BackupKeyMetadata: Sendable, CustomDebugStringConvertible {
        let dataKey: SymmetricKey
        let headerDigest: ByStoreDomain.SHA256Digest
        let backup: BackupID

        var debugDescription: String { "BSTX backup key metadata (<redacted>)" }
    }

    struct PairingPayload: Sendable, CustomDebugStringConvertible {
        let protocolKind: PairingProtocol
        let liveIdentifier: DevicePeerIdentifier
        let publicKey: PublicKeyFingerprint
        let record: Data

        var debugDescription: String { "BSTX pairing payload (<redacted>)" }
    }

    enum Payload: Sendable, CustomDebugStringConvertible {
        case identity(IdentityPayload)
        case account(AccountPayload)
        case backupKeyMetadata(BackupKeyMetadata)
        case pairing(PairingPayload)

        var kind: Kind {
            switch self {
            case .identity: .identity
            case .account: .account
            case .backupKeyMetadata: .backupKeyMetadata
            case .pairing: .pairing
            }
        }

        var debugDescription: String { "BSTX v1 \(kind) (<redacted>)" }
    }

    /// The owner verifies the request, password confirmation and live export authority. If the
    /// owner knows an omitted Apple password, it supplies the exact bytes for the reuse check.
    static func seal(
        _ payload: Payload, passwordUTF8: Data, context: Context,
        consentToIncludeApplePassword: Bool = false, knownApplePasswordUTF8: Data? = nil
    ) throws -> Data {
        try context.check()
        try validatePassword(passwordUTF8, context: context)
        if let knownApplePasswordUTF8, knownApplePasswordUTF8 == passwordUTF8 {
            throw context.failure(.userRejected, phase: .validating)
        }
        let fields: [String: Any]
        switch payload {
        case .identity(let identity):
            fields = try identityFields(identity, context: context)
        case .account(let account):
            var accountFields: [String: Any] = ["version": 1, "email": account.email.rawValue]
            if let password = account.applePassword {
                guard consentToIncludeApplePassword, !password.utf8.elementsEqual(passwordUTF8) else {
                    throw context.failure(.userRejected, phase: .validating)
                }
                try validateApplePassword(password, context: context)
                accountFields["applePassword"] = password
            }
            if let identity = account.identity {
                accountFields["identity"] = try identityFields(identity, context: context)
            }
            if let provider = account.providerState {
                try validateProvider(provider, context: context)
                var providerFields: [String: Any] = [
                    "providerID": provider.providerID.rawValue, "mode": provider.mode.rawValue
                ]
                providerFields["endpointURL"] = provider.endpoint?.url.absoluteString
                if let adi = provider.adiState {
                    providerFields["adiState"] = ["identifier": adi.identifier, "blob": adi.blob.base64EncodedString()]
                }
                accountFields["providerState"] = providerFields
            }
            fields = accountFields
        case .backupKeyMetadata(let backup):
            guard backup.dataKey.bitCount == 256, backup.backup.recordID.rawValue != zeroUUID else {
                throw context.failure(.invalidInput, phase: .validating)
            }
            fields = [
                "version": 1,
                "dataKey": backup.dataKey.withUnsafeBytes { Data($0).base64EncodedString() },
                "headerSHA256": backup.headerDigest.bytes.base64EncodedString(),
                "manifestSHA256": backup.backup.manifestDigest.digest.bytes.base64EncodedString(),
                "backupID": backup.backup.recordID.rawValue.uuidString.lowercased(),
                "backupSchema": 1
            ]
        case .pairing(let pairing):
            guard !pairing.record.isEmpty, pairing.record.count <= Kind.pairing.maximumCiphertextBytes else {
                throw context.failure(.invalidInput, phase: .validating)
            }
            fields = [
                "version": 1, "protocol": pairing.protocolKind.rawValue,
                "expectedPeer": ["liveIdentifier": pairing.liveIdentifier.rawValue,
                                 "publicKeySHA256": pairing.publicKey.digest.bytes.base64EncodedString()],
                "record": pairing.record.base64EncodedString()
            ]
        }
        var bytes = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
        defer { bytes.resetBytes(in: bytes.startIndex..<bytes.endIndex) }
        return try seal(bytes, kind: payload.kind, passwordUTF8: passwordUTF8, context: context)
    }

    static func openPayload(
        _ envelope: Data, expectedKind: Kind, passwordUTF8: Data, context: Context
    ) throws -> Payload {
        var bytes = try open(envelope, expectedKind: expectedKind, passwordUTF8: passwordUTF8, context: context)
        defer { bytes.resetBytes(in: bytes.startIndex..<bytes.endIndex) }
        do {
            let fields = try bytes.withUnsafeBytes { raw in
                var parser = BSTXJSONParser(bytes: raw.bindMemory(to: UInt8.self), context: context)
                return try parser.parse()
            }
            let payload = try decode(fields, kind: expectedKind, context: context)
            try context.check()
            return payload
        } catch let failure as Failure where failure.code == .cancelled || failure.code == .deadlineExceeded
            || failure.code == .integrityFailure {
            throw failure
        } catch {
            // Decoding errors can include the raw key or input. Preserve only the failure category.
            throw context.failure(.invalidInput, phase: .validating)
        }
    }

    struct PreparedIdentityExport: Sendable, CustomDebugStringConvertible {
        let file: ProtectedFileReference
        let deadline: MonotonicDeadline
        fileprivate let encrypted: Data

        var debugDescription: String { "BSTX prepared export (<redacted>)" }
    }

    /// M06 supplies the exact authorized identity scope and a reserved output ID. It can hold
    /// the exact reference durably before any write, even if the storage receipt is later lost.
    static func prepareIdentityExport(
        _ identity: IdentityPayload, outputID: UUID, passwordUTF8: Data, knownApplePasswordUTF8: Data? = nil,
        generations: ContextGenerations, authorization: FileScope, context: Context
    ) throws -> PreparedIdentityExport {
        try context.check()
        let now = context.clock.now()
        try authorization.validate(action: .write, owner: .identities, operation: context.operation,
                                   scope: context.scope, generations: generations, at: now)
        let limit = try now.advanced(byNanoseconds: ProtectedFileStore.maximumLeaseDurationNanoseconds)
        guard outputID != zeroUUID, authorization.rootID != zeroUUID,
              context.scope.accountID != nil, context.scope.teamID != nil,
              context.scope.deviceID == nil, context.scope.appID == nil, context.scope.sourceID == nil,
              generations.account != nil, generations.team != nil,
              generations.session == nil, generations.device == nil, generations.pairing == nil,
              authorization.deadline.instant <= min(limit, context.deadline.instant) else {
            throw context.failure(.invalidInput, phase: .validating)
        }
        let scoped = Context(operation: context.operation, scope: context.scope, deadline: authorization.deadline,
                             clock: context.clock)
        let encrypted = try seal(.identity(identity), passwordUTF8: passwordUTF8, context: scoped,
                                 knownApplePasswordUTF8: knownApplePasswordUTF8)
        let file = try ProtectedFileReference(
            id: outputID, rootID: authorization.rootID, owner: .identities, operation: context.operation, scope: context.scope,
            generations: generations, digest: ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: encrypted))),
            byteCount: UInt64(encrypted.count), revision: 1
        )
        try scoped.check()
        return PreparedIdentityExport(file: file, deadline: authorization.deadline, encrypted: encrypted)
    }

    /// Stages encrypted bytes only. The owner claims an export lease separately.
    static func stageIdentity(
        _ output: PreparedIdentityExport, authorization: FileScope, files: ProtectedFileStore, context: Context
    ) async throws -> FileReceipt {
        try context.check()
        let file = output.file
        guard file.operation == context.operation, file.scope == context.scope, authorization.rootID == file.rootID,
              authorization.deadline.instant == output.deadline.instant,
              output.deadline.instant <= context.deadline.instant else {
            throw context.failure(.staleGeneration, phase: .validating)
        }
        try authorization.validate(action: .write, owner: file.owner, operation: context.operation,
                                   scope: context.scope, generations: file.generations, at: context.clock.now())
        let stage = try ProtectedFileStage(
            id: file.id, source: .identityExport, operation: file.operation, scope: file.scope,
            generations: file.generations, digest: file.digest, byteCount: file.byteCount, deadline: output.deadline
        )
        return try await files.stageIdentityExport(stage, bytes: output.encrypted, authorization: authorization)
    }

    private static let maximumCertificateBytes = 1_048_576
    private static let maximumPrivateKeyBytes = 64 * 1_024
    private static let zeroUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    private static func decode(_ fields: BSTXJSONObject, kind: Kind, context: Context) throws -> Payload {
        switch kind {
        case .identity:
            return .identity(try decodeIdentity(fields, context: context))
        case .account:
            try fields.require(["version", "email"], optional: ["applePassword", "identity", "providerState"])
            let email = try AccountEmailLocator(rawValue: fields.string("email"))
            let password = try fields.optionalString("applePassword")
            if let password { try validateApplePassword(password, context: context) }
            let identity = try fields.optionalObject("identity").map { try decodeIdentity($0, context: context) }
            let provider = try fields.optionalObject("providerState").map { try decodeProvider($0, context: context) }
            return .account(AccountPayload(email: email, applePassword: password, identity: identity, providerState: provider))
        case .backupKeyMetadata:
            try fields.require(["version", "dataKey", "headerSHA256", "manifestSHA256", "backupID", "backupSchema"])
            let idText = try fields.string("backupID")
            guard let uuid = UUID(uuidString: idText), uuid != zeroUUID, uuid.uuidString.lowercased() == idText else {
                throw BSTXJSONError.invalid
            }
            try fields.version("backupSchema")
            var key = try fields.binary("dataKey", maximum: 32)
            defer { key.resetBytes(in: key.startIndex..<key.endIndex) }
            guard key.count == 32 else { throw BSTXJSONError.invalid }
            let header = try fields.digest("headerSHA256")
            let manifest = try fields.digest("manifestSHA256")
            return .backupKeyMetadata(BackupKeyMetadata(dataKey: SymmetricKey(data: key), headerDigest: header,
                backup: BackupID(recordID: BackupRecordID(uuid), manifestDigest: BackupManifestDigest(digest: manifest))))
        case .pairing:
            try fields.require(["version", "protocol", "expectedPeer", "record"])
            guard let protocolKind = try PairingProtocol(rawValue: fields.string("protocol")) else {
                throw BSTXJSONError.invalid
            }
            let peer = try fields.object("expectedPeer")
            try peer.require(["liveIdentifier", "publicKeySHA256"])
            let id = try DevicePeerIdentifier(peer.string("liveIdentifier"))
            let publicKey = try PublicKeyFingerprint(digest: peer.digest("publicKeySHA256"))
            let record = try fields.binary("record", maximum: Kind.pairing.maximumCiphertextBytes)
            return .pairing(PairingPayload(protocolKind: protocolKind, liveIdentifier: id, publicKey: publicKey, record: record))
        }
    }

    private static func decodeIdentity(_ fields: BSTXJSONObject, context: Context) throws -> IdentityPayload {
        try fields.require(["version", "certificateDER", "privateKeyPKCS8", "keyAlgorithm", "publicKeySHA256"])
        guard try fields.string("keyAlgorithm") == "rsa" else { throw BSTXJSONError.invalid }
        let certificate = try fields.binary("certificateDER", maximum: maximumCertificateBytes)
        let publicKey = try PublicKeyFingerprint(digest: fields.digest("publicKeySHA256"))
        var key = try fields.binary("privateKeyPKCS8", maximum: maximumPrivateKeyBytes)
        do {
            let payload = IdentityPayload(certificateDER: certificate, privateKeyPKCS8: key, publicKey: publicKey)
            try validateIdentity(payload, context: context)
            return payload
        } catch {
            key.resetBytes(in: key.startIndex..<key.endIndex)
            throw error
        }
    }

    private static func identityFields(_ identity: IdentityPayload, context: Context) throws -> [String: Any] {
        try validateIdentity(identity, context: context)
        return ["version": 1, "certificateDER": identity.certificateDER.base64EncodedString(),
                "privateKeyPKCS8": identity.privateKeyPKCS8.base64EncodedString(), "keyAlgorithm": "rsa",
                "publicKeySHA256": identity.publicKey.digest.bytes.base64EncodedString()]
    }

    private static func validateIdentity(_ identity: IdentityPayload, context: Context) throws {
        try context.check()
        guard (1...maximumPrivateKeyBytes).contains(identity.privateKeyPKCS8.count),
              (1...maximumCertificateBytes).contains(identity.certificateDER.count) else {
            throw context.failure(.invalidInput, phase: .validating)
        }
        var nativeContext = context
        try withUnsafeMutablePointer(to: &nativeContext) { fence in
            var matches: Int32 = 0
            var bits: UInt32 = 0
            var isRSA: Int32 = 0
            let status = identity.privateKeyPKCS8.withUnsafeBytes { key in
                identity.certificateDER.withUnsafeBytes { certificate in
                    bystore_pkcs8_matches_certificate(key.bindMemory(to: UInt8.self).baseAddress, key.count,
                        certificate.bindMemory(to: UInt8.self).baseAddress, certificate.count, &matches, &bits, &isRSA,
                        nativeCheck, fence)
                }
            }
            try context.check()
            guard status == 0, isRSA == 1, (2048...8192).contains(bits) else {
                throw context.failure(.invalidInput, phase: .validating)
            }
            guard matches == 1 else { throw context.failure(.integrityFailure, phase: .validating) }
            var certificateDigest = [UInt8](repeating: 0, count: 32)
            var publicKeyDigest = [UInt8](repeating: 0, count: 32)
            var notBefore: Int64 = 0
            var notAfter: Int64 = 0
            let metadataStatus = identity.certificateDER.withUnsafeBytes { certificate in
                bystore_certificate_metadata(certificate.bindMemory(to: UInt8.self).baseAddress, certificate.count,
                    &certificateDigest, &publicKeyDigest, &notBefore, &notAfter, &bits, &isRSA, nativeCheck, fence)
            }
            try context.check()
            guard metadataStatus == 0, notBefore < notAfter else {
                throw context.failure(.invalidInput, phase: .validating)
            }
            guard identity.publicKey.digest.bytes.elementsEqual(publicKeyDigest),
                  certificateDigest.elementsEqual(SHA256.hash(data: identity.certificateDER)) else {
                throw context.failure(.integrityFailure, phase: .validating)
            }
        }
    }

    // The existing M06 shim calls back synchronously before and after each native operation.
    private static let nativeCheck: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { raw in
        guard let raw else { return 3 }
        let context = raw.assumingMemoryBound(to: Context.self).pointee
        if Task.isCancelled { return 1 }
        return context.deadline.isExpired(at: context.clock.now()) ? 2 : 0
    }

    private static func decodeProvider(_ fields: BSTXJSONObject, context: Context) throws -> ProviderState {
        try fields.require(["providerID", "mode"], optional: ["endpointURL", "adiState"])
        guard let mode = try AnisetteProviderMode(rawValue: fields.string("mode")) else { throw BSTXJSONError.invalid }
        let endpoint = try fields.optionalString("endpointURL").map { text in
            guard text.utf8.count <= ProviderRegistryEndpoint.maximumUTF8Bytes,
                  let url = URL(string: text), url.absoluteString.utf8.elementsEqual(text.utf8) else {
                throw BSTXJSONError.invalid
            }
            return try ProviderEndpoint(url: url)
        }
        let adi = try fields.optionalObject("adiState").map { state in
            try state.require(["identifier", "blob"])
            return try ADIState(identifier: state.string("identifier"),
                                blob: state.binary("blob", maximum: ScopedVault.maximumSecretBytes))
        }
        let result = try ProviderState(providerID: ProviderID(fields.string("providerID")), mode: mode,
                                       endpoint: endpoint, adiState: adi)
        try validateProvider(result, context: context)
        return result
    }

    private static func validateProvider(_ provider: ProviderState, context: Context) throws {
        guard isOpaqueIdentifier(provider.providerID.rawValue),
              (provider.mode == .remote) == (provider.endpoint != nil),
              provider.endpoint.map({ $0.url.absoluteString.utf8.count <= ProviderRegistryEndpoint.maximumUTF8Bytes }) ?? true
        else { throw context.failure(.invalidInput, phase: .validating) }
        if let adi = provider.adiState {
            guard isOpaqueIdentifier(adi.identifier), (1...ScopedVault.maximumSecretBytes).contains(adi.blob.count) else {
                throw context.failure(.invalidInput, phase: .validating)
            }
        }
    }

    private static func isOpaqueIdentifier(_ value: String) -> Bool {
        let forbidden = CharacterSet.controlCharacters.union(.whitespacesAndNewlines)
        return (1...256).contains(value.utf8.count) && !value.unicodeScalars.contains(where: forbidden.contains)
    }

    private static func validateApplePassword(_ password: String, context: Context) throws {
        guard (1...ScopedVault.maximumSecretBytes).contains(password.utf8.count) else {
            throw context.failure(.invalidInput, phase: .validating)
        }
    }
}

private enum BSTXJSONError: Error { case invalid }

private struct BSTXJSONObject {
    enum Value {
        case text(String)
        case object(BSTXJSONObject)
        case version
        case legacyNull
    }

    let fields: [String: Value]

    func require(_ required: Set<String>, optional: Set<String> = []) throws {
        let keys = Set(fields.keys)
        guard required.isSubset(of: keys), keys.isSubset(of: required.union(optional)) else { throw BSTXJSONError.invalid }
        if required.contains("version") { try version("version") }
    }

    func string(_ name: String) throws -> String {
        guard case .text(let value)? = fields[name] else { throw BSTXJSONError.invalid }
        return value
    }

    func object(_ name: String) throws -> BSTXJSONObject {
        guard case .object(let value)? = fields[name] else { throw BSTXJSONError.invalid }
        return value
    }

    func optionalString(_ name: String) throws -> String? { try fields[name].map { _ in try string(name) } }
    func optionalObject(_ name: String) throws -> BSTXJSONObject? { try fields[name].map { _ in try object(name) } }

    func legacyText(_ name: String) throws -> String? {
        if case .legacyNull? = fields[name] { return nil }
        return try optionalString(name)
    }

    func legacyAlias(_ current: String, _ previous: String) throws -> String {
        let primary = try legacyText(current)
        let alias = try legacyText(previous)
        if let primary {
            guard alias == nil || alias == primary else { throw BSTXJSONError.invalid }
            return current
        }
        guard alias != nil else { throw BSTXJSONError.invalid }
        return previous
    }

    func version(_ name: String) throws {
        guard case .version? = fields[name] else { throw BSTXJSONError.invalid }
    }

    func binary(_ name: String, maximum: Int) throws -> Data {
        let text = try string(name)
        guard (4...((maximum + 2) / 3) * 4).contains(text.utf8.count),
              let data = Data(base64Encoded: text), (1...maximum).contains(data.count),
              data.base64EncodedString() == text else { throw BSTXJSONError.invalid }
        return data
    }

    func digest(_ name: String) throws -> ByStoreDomain.SHA256Digest {
        try ByStoreDomain.SHA256Digest(bytes: binary(name, maximum: 32))
    }
}

/// Foundation accepts duplicate object members. This small, closed grammar admits only the
/// object, UTF-8 string and exact integer version tokens used by the four wire schemas.
private struct BSTXJSONParser {
    let bytes: UnsafeBufferPointer<UInt8>
    let context: BSTXCodec.Context
    let legacyAccount: Bool
    private var cursor = 0

    init(bytes: UnsafeBufferPointer<UInt8>, context: BSTXCodec.Context, legacyAccount: Bool = false) {
        self.bytes = bytes
        self.context = context
        self.legacyAccount = legacyAccount
    }

    mutating func parse() throws -> BSTXJSONObject {
        let result = try object(depth: 0)
        try skipWhitespace()
        guard cursor == bytes.count else { throw BSTXJSONError.invalid }
        return result
    }

    private mutating func object(depth: Int) throws -> BSTXJSONObject {
        try context.check()
        guard depth <= 2 else { throw BSTXJSONError.invalid }
        try consume(0x7B)
        var fields: [String: BSTXJSONObject.Value] = [:]
        try skipWhitespace()
        if take(0x7D) { return BSTXJSONObject(fields: fields) }
        while true {
            guard fields.count < (legacyAccount ? 12 : 6) else { throw BSTXJSONError.invalid }
            let key = try string(maximumTokenBytes: 128)
            guard key.utf8.allSatisfy({ (0x21...0x7E).contains($0) }), fields[key] == nil else {
                throw BSTXJSONError.invalid
            }
            try consume(0x3A)
            try skipWhitespace()
            guard cursor < bytes.count else { throw BSTXJSONError.invalid }
            switch bytes[cursor] {
            case 0x22: fields[key] = .text(try string(maximumTokenBytes: bytes.count))
            case 0x7B where !legacyAccount: fields[key] = .object(try object(depth: depth + 1))
            case 0x31 where !legacyAccount:
                cursor += 1
                fields[key] = .version
            case 0x6E where legacyAccount:
                guard take(0x6E), take(0x75), take(0x6C), take(0x6C) else { throw BSTXJSONError.invalid }
                fields[key] = .legacyNull
            default: throw BSTXJSONError.invalid
            }
            try skipWhitespace()
            if take(0x7D) { return BSTXJSONObject(fields: fields) }
            try consume(0x2C)
        }
    }

    private mutating func string(maximumTokenBytes: Int) throws -> String {
        try consume(0x22)
        let start = cursor
        let end = cursor + min(maximumTokenBytes, bytes.count - cursor)
        var escaped = false
        while cursor < end {
            if (cursor - start).isMultiple(of: 65_536) { try context.check() }
            let byte = bytes[cursor]
            cursor += 1
            switch byte {
            case 0..<0x20: throw BSTXJSONError.invalid
            case 0x22:
                if escaped {
                    let token = bytes[(start - 1)..<cursor]
                    guard String(bytes: token, encoding: .utf8) != nil else { throw BSTXJSONError.invalid }
                    return try JSONDecoder().decode(String.self, from: Data(token))
                }
                guard let text = String(bytes: bytes[start..<(cursor - 1)], encoding: .utf8) else {
                    throw BSTXJSONError.invalid
                }
                return text
            case 0x5C:
                guard cursor < end else { throw BSTXJSONError.invalid }
                cursor += 1
                escaped = true
            default: break
            }
        }
        throw BSTXJSONError.invalid
    }

    private mutating func consume(_ byte: UInt8) throws {
        try skipWhitespace()
        guard take(byte) else { throw BSTXJSONError.invalid }
    }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard cursor < bytes.count, bytes[cursor] == byte else { return false }
        cursor += 1
        return true
    }

    private mutating func skipWhitespace() throws {
        while cursor < bytes.count {
            if cursor.isMultiple(of: 65_536) { try context.check() }
            switch bytes[cursor] {
            case 0x20, 0x09, 0x0A, 0x0D: cursor += 1
            default: return
            }
        }
    }
}
