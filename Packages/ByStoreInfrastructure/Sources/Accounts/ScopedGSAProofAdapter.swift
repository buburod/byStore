import ByStoreDomain
import CryptoKit
import Foundation
import OpenSSLCrypto
#if canImport(GSACryptoKit)
import GSACryptoKit
#endif

/// Runs one GSA proof exchange under the current M03 authority. Session adoption belongs to Accounts.
public actor ScopedGSAProofAdapter {
    public enum PasswordProfile: String, CaseIterable, Sendable {
        case s2k
        case s2kFO = "s2k_fo"
    }

    public struct ServerChallenge: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let profile: PasswordProfile
        public let salt: Data
        public let rounds: Int
        public let publicKey: Data

        public init(profile: PasswordProfile, salt: Data, rounds: Int, publicKey: Data) {
            self.profile = profile
            self.salt = salt
            self.rounds = rounds
            self.publicKey = publicKey
        }

        public var description: String { "ScopedGSAProofAdapter.ServerChallenge(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct VerifiedSession: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let operation: OperationIdentity
        public let scope: AccountTeamScope
        public let provider: ProviderPolicyReference
        public let deadline: MonotonicDeadline
        fileprivate let key: Data

        /// Lends the proof-verified key to the current account owner for this exchange.
        public func withKey<Result>(operation: OperationIdentity, scope: AccountTeamScope,
                                    provider: ProviderPolicyReference, at now: MonotonicInstant,
                                    _ body: (UnsafeRawBufferPointer) throws -> Result) throws -> Result {
            if Task.isCancelled {
                throw ScopedGSAProofAdapter.failure(.cancelled, operation: self.operation, scope: self.scope.scope)
            }
            guard !deadline.isExpired(at: now) else {
                throw ScopedGSAProofAdapter.failure(.deadlineExceeded, operation: self.operation, scope: self.scope.scope)
            }
            guard operation == self.operation, scope == self.scope, provider == self.provider else {
                throw ScopedGSAProofAdapter.failure(.staleGeneration, operation: self.operation, scope: self.scope.scope)
            }
            return try key.withUnsafeBytes(body)
        }

        public var description: String { "ScopedGSAProofAdapter.VerifiedSession(<redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias CurrentAuthority = @Sendable (AccountTeamScope) async throws -> (AccountTeamScope, ProviderPolicyReference)
    public typealias Begin = @Sendable (Data, [PasswordProfile]) async throws -> ServerChallenge
    public typealias Complete = @Sendable (Data) async throws -> Data

    protocol Client: AnyObject {
        func begin() -> Data?
        func respond(username: String, passwordKey: Data, challenge: ServerChallenge) -> Data?
        func sessionKey() -> Data?
    }

    typealias PasswordDerivation = @Sendable (UnsafeRawBufferPointer, ServerChallenge) -> Data?
    // The pinned GSA variant uses the fixed 2048-bit RFC 5054 group and 32-byte SHA-256 proofs.
    static let publicKeyBytes = 256
    static let maximumSaltBytes = 64
    static let maximumRounds = 1_000_000
    private static let proofBytes = 32
    private static let maximumTrackedAttempts = 256
    private static let maximumConcurrentAttempts = 4

    private let current: CurrentAuthority
    private let vault: any VaultSecretInputAccess
    private let clock: any MonotonicClock
    private let makeClient: @Sendable () -> (any Client)?
    private let derivePassword: PasswordDerivation
    private var attempts: [AttemptID: MonotonicDeadline] = [:]
    private var activeAttempts = 0

    init(vault: any VaultSecretInputAccess, current: @escaping CurrentAuthority, clock: any MonotonicClock,
         makeClient: @escaping @Sendable () -> (any Client)?, derivePassword: @escaping PasswordDerivation) {
        self.vault = vault
        self.current = current
        self.clock = clock
        self.makeClient = makeClient
        self.derivePassword = derivePassword
    }

    #if canImport(GSACryptoKit)
    /// Available in the product that explicitly selects the pinned GSA implementation.
    public init(vault: any VaultSecretInputAccess, current: @escaping CurrentAuthority, clock: any MonotonicClock) {
        self.init(vault: vault, current: current, clock: clock,
                  makeClient: PinnedGSAClient.init, derivePassword: Self.derivePinnedPassword)
    }
    #endif

    public func verify(_ input: LoginInput, authorization: VaultScope, begin: Begin,
                       complete: Complete) async throws -> VerifiedSession {
        try checkInput(input)
        let now = clock.now()
        attempts = attempts.filter { !$0.value.isExpired(at: now) }
        guard attempts[input.operation.attemptID] == nil else { throw failure(.userRejected, input) }
        guard activeAttempts < Self.maximumConcurrentAttempts, attempts.count < Self.maximumTrackedAttempts else {
            throw failure(.unavailable, input)
        }
        guard authorization.owner == .accounts, authorization.allowedActions.contains(.borrow),
              authorization.allowedPurposes.contains(.accountCredential),
              authorization.scope == input.scope.scope, authorization.generations == input.scope.generations,
              authorization.operation == input.operation else { throw failure(.userRejected, input) }
        guard !authorization.deadline.isExpired(at: now) else { throw failure(.deadlineExceeded, input) }
        attempts[input.operation.attemptID] = input.deadline
        activeAttempts += 1
        defer { activeAttempts -= 1 }

        try await checkAuthority(input)
        guard let client = makeClient(), let clientPublic = client.begin(),
              clientPublic.count == Self.publicKeyBytes, Self.isGroupElement(clientPublic),
              clientPublic != Self.groupIdentity else {
            throw failure(.backendFailure, input)
        }

        try checkInput(input)
        let challenge = try await read(input) { try await begin(clientPublic, PasswordProfile.allCases) }
        try await checkAuthority(input)
        guard (1...Self.maximumSaltBytes).contains(challenge.salt.count),
              (1...Self.maximumRounds).contains(challenge.rounds),
              Self.isGroupElement(challenge.publicKey) else { throw failure(.invalidInput, input) }

        let firstProof = try makeClientProof(input, authorization: authorization, client: client, challenge: challenge)
        try await checkAuthority(input)
        let serverProof = try await read(input) { try await complete(firstProof) }
        try await checkAuthority(input)
        guard serverProof.count == Self.proofBytes else { throw failure(.invalidInput, input) }
        guard var key = client.sessionKey(), key.count == Self.proofBytes else { throw failure(.backendFailure, input) }
        defer { key.resetBytes(in: key.startIndex..<key.endIndex) }

        // The intermediate key stays private to the exchange. Compare the transcript proof using
        // the existing pinned libcrypto primitive before constructing any owner-facing key value.
        let expected = CryptoKit.SHA256.hash(data: clientPublic + firstProof + key)
        let verified = expected.withUnsafeBytes { expected in
            serverProof.withUnsafeBytes { received in
                CRYPTO_memcmp(expected.baseAddress, received.baseAddress, Self.proofBytes) == 0
            }
        }
        guard verified else { throw failure(.integrityFailure, input) }
        try checkTime(input)
        return VerifiedSession(operation: input.operation, scope: input.scope, provider: input.providerPolicy,
                               deadline: input.deadline, key: key)
    }

    private func makeClientProof(_ input: LoginInput, authorization: VaultScope, client: any Client,
                                 challenge: ServerChallenge) throws -> Data {
        var proof: Data?
        do {
            try vault.withSecretInput(input.password, authorization: authorization, at: clock.now()) { bytes, binding in
                try checkInput(input)
                guard binding.issuer == input.password.issuer,
                      (1...ScopedVault.maximumSecretBytes).contains(bytes.count) else { throw failure(.invalidInput, input) }
                guard var key = derivePassword(bytes, challenge), key.count == Self.proofBytes else {
                    throw failure(.backendFailure, input)
                }
                defer { key.resetBytes(in: key.startIndex..<key.endIndex) }
                try checkInput(input)
                proof = client.respond(username: input.emailLocator.rawValue, passwordKey: key, challenge: challenge)
                try checkInput(input)
                guard proof?.count == Self.proofBytes else { throw failure(.integrityFailure, input) }
            }
        } catch is CancellationError {
            throw failure(.cancelled, input)
        } catch let problem as Failure {
            throw problem
        } catch {
            throw failure(.unavailable, input)
        }
        guard let proof else { throw failure(.backendFailure, input) }
        return proof
    }

    private func checkAuthority(_ input: LoginInput) async throws {
        try checkTime(input)
        let (scope, provider) = try await read(input) { try await current(input.scope) }
        try checkTime(input)
        guard scope == input.scope, provider == input.providerPolicy else { throw failure(.staleGeneration, input) }
    }

    private func checkInput(_ input: LoginInput) throws {
        try checkTime(input)
        try input.validate(at: clock.now())
    }

    private func checkTime(_ input: LoginInput) throws {
        if Task.isCancelled { throw failure(.cancelled, input) }
        if input.deadline.isExpired(at: clock.now()) { throw failure(.deadlineExceeded, input) }
    }

    private func read<Value: Sendable>(_ input: LoginInput, _ body: () async throws -> Value) async throws -> Value {
        do {
            return try await body()
        } catch is CancellationError {
            throw failure(.cancelled, input)
        } catch let problem as Failure {
            throw problem
        } catch {
            throw failure(.unavailable, input)
        }
    }

    // The pinned client exposes only its fixed-width public value. Reject the
    // identity produced by a zero ephemeral before starting the exchange.
    private static let groupIdentity = Data(repeating: 0, count: publicKeyBytes - 1) + Data([1])

    private static func isGroupElement(_ bytes: Data) -> Bool {
        guard (1...publicKeyBytes).contains(bytes.count) else { return false }
        // Preserve the exact transcript bytes, either minimal unsigned or group-width.
        if bytes.count < publicKeyBytes { return bytes.first != 0 }
        return bytes.contains(where: { $0 != 0 }) && bytes.lexicographicallyPrecedes(groupModulus)
    }

    // Public, fixed RFC 5054 2048-bit modulus. A peer supplies only its public group element.
    private static let groupModulus = Data([
        0xAC, 0x6B, 0xDB, 0x41, 0x32, 0x4A, 0x9A, 0x9B, 0xF1, 0x66, 0xDE, 0x5E, 0x13, 0x89, 0x58, 0x2F,
        0xAF, 0x72, 0xB6, 0x65, 0x19, 0x87, 0xEE, 0x07, 0xFC, 0x31, 0x92, 0x94, 0x3D, 0xB5, 0x60, 0x50,
        0xA3, 0x73, 0x29, 0xCB, 0xB4, 0xA0, 0x99, 0xED, 0x81, 0x93, 0xE0, 0x75, 0x77, 0x67, 0xA1, 0x3D,
        0xD5, 0x23, 0x12, 0xAB, 0x4B, 0x03, 0x31, 0x0D, 0xCD, 0x7F, 0x48, 0xA9, 0xDA, 0x04, 0xFD, 0x50,
        0xE8, 0x08, 0x39, 0x69, 0xED, 0xB7, 0x67, 0xB0, 0xCF, 0x60, 0x95, 0x17, 0x9A, 0x16, 0x3A, 0xB3,
        0x66, 0x1A, 0x05, 0xFB, 0xD5, 0xFA, 0xAA, 0xE8, 0x29, 0x18, 0xA9, 0x96, 0x2F, 0x0B, 0x93, 0xB8,
        0x55, 0xF9, 0x79, 0x93, 0xEC, 0x97, 0x5E, 0xEA, 0xA8, 0x0D, 0x74, 0x0A, 0xDB, 0xF4, 0xFF, 0x74,
        0x73, 0x59, 0xD0, 0x41, 0xD5, 0xC3, 0x3E, 0xA7, 0x1D, 0x28, 0x1E, 0x44, 0x6B, 0x14, 0x77, 0x3B,
        0xCA, 0x97, 0xB4, 0x3A, 0x23, 0xFB, 0x80, 0x16, 0x76, 0xBD, 0x20, 0x7A, 0x43, 0x6C, 0x64, 0x81,
        0xF1, 0xD2, 0xB9, 0x07, 0x87, 0x17, 0x46, 0x1A, 0x5B, 0x9D, 0x32, 0xE6, 0x88, 0xF8, 0x77, 0x48,
        0x54, 0x45, 0x23, 0xB5, 0x24, 0xB0, 0xD5, 0x7D, 0x5E, 0xA7, 0x7A, 0x27, 0x75, 0xD2, 0xEC, 0xFA,
        0x03, 0x2C, 0xFB, 0xDB, 0xF5, 0x2F, 0xB3, 0x78, 0x61, 0x60, 0x27, 0x90, 0x04, 0xE5, 0x7A, 0xE6,
        0xAF, 0x87, 0x4E, 0x73, 0x03, 0xCE, 0x53, 0x29, 0x9C, 0xCC, 0x04, 0x1C, 0x7B, 0xC3, 0x08, 0xD8,
        0x2A, 0x56, 0x98, 0xF3, 0xA8, 0xD0, 0xC3, 0x82, 0x71, 0xAE, 0x35, 0xF8, 0xE9, 0xDB, 0xFB, 0xB6,
        0x94, 0xB5, 0xC8, 0x03, 0xD8, 0x9F, 0x7A, 0xE4, 0x35, 0xDE, 0x23, 0x6D, 0x52, 0x5F, 0x54, 0x75,
        0x9B, 0x65, 0xE3, 0x72, 0xFC, 0xD6, 0x8E, 0xF2, 0x0F, 0xA7, 0x11, 0x1F, 0x9E, 0x4A, 0xFF, 0x73
    ])

    private func failure(_ code: FailureCode, _ input: LoginInput) -> Failure {
        Self.failure(code, operation: input.operation, scope: input.scope.scope)
    }

    private static func failure(_ code: FailureCode, operation: OperationIdentity, scope: Scope) -> Failure {
        let cancelled = code == .cancelled || code == .deadlineExceeded
        let stale = code == .staleGeneration || code == .userRejected
        return Failure(classification: .init(domain: cancelled ? .cancellation : stale ? .authorization : .authentication,
            code: code, phase: code == .integrityFailure ? .verified : .validating, retry: .newAttempt,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .startNewAttempt),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }

    #if canImport(GSACryptoKit)
    static func derivePinnedPassword(_ bytes: UnsafeRawBufferPointer, _ challenge: ServerChallenge) -> Data? {
        var hasher = CryptoKit.SHA256()
        hasher.update(bufferPointer: bytes)
        var digest = Data(hasher.finalize())
        defer { digest.resetBytes(in: digest.startIndex..<digest.endIndex) }
        var kdfInput: Data
        switch challenge.profile {
        case .s2k: kdfInput = digest
        case .s2kFO:
            let hex = Array("0123456789abcdef".utf8)
            kdfInput = Data(digest.flatMap { [hex[Int($0 >> 4)], hex[Int($0 & 15)]] })
        }
        defer { kdfInput.resetBytes(in: kdfInput.startIndex..<kdfInput.endIndex) }
        return CryptoUtilities.pbkdf2SHA256(password: kdfInput, salt: challenge.salt, rounds: challenge.rounds,
                                            outputLength: proofBytes)
    }
    #endif
}

#if canImport(GSACryptoKit)
private final class PinnedGSAClient: ScopedGSAProofAdapter.Client {
    private let client: SRPClient

    init?() {
        guard let client = SRPClient(), client.exchangeSize() == ScopedGSAProofAdapter.publicKeyBytes else { return nil }
        self.client = client
    }

    func begin() -> Data? { client.startAuthentication() }

    func respond(username: String, passwordKey: Data, challenge: ScopedGSAProofAdapter.ServerChallenge) -> Data? {
        client.processChallenge(username: username, password: passwordKey, salt: challenge.salt,
                                serverPublicKey: challenge.publicKey)
    }

    func sessionKey() -> Data? { client.sessionKey() }
}
#endif
