import ByStoreDomain
@testable import ByStoreInfrastructure
import CryptoKit
import Foundation
import XCTest

@MainActor
final class BSTACC0002Tests: XCTestCase {
    func testVerifiedKeyIsBoundToCurrentAttemptScopeProviderAndDeadline() async throws {
        let f = try GSAFixture()
        let adapter = f.adapter()
        let result = try await f.verify(adapter)
        XCTAssertEqual(result.operation, f.input.operation)
        XCTAssertEqual(result.scope, f.input.scope)
        XCTAssertEqual(result.provider, f.input.providerPolicy)
        XCTAssertEqual(try result.withKey(operation: f.input.operation, scope: f.input.scope,
            provider: f.input.providerPolicy, at: f.clock.now(), { Data($0) }), GSAFixture.key)
        let other = try GSAFixture()
        XCTAssertThrowsError(try result.withKey(operation: other.input.operation, scope: f.input.scope,
            provider: f.input.providerPolicy, at: f.clock.now(), { _ in XCTFail("Foreign attempt must not borrow.") })) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try result.withKey(operation: f.input.operation, scope: f.input.scope,
            provider: f.input.providerPolicy, at: f.input.deadline.instant, { _ in XCTFail("Expired key must not be borrowed.") })) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertEqual(f.vault.borrowed, 1)
        XCTAssertFalse(String(describing: result).contains("private"))
        XCTAssertFalse(String(reflecting: result).contains(f.input.scope.accountID.rawValue.uuidString))
    }

    func testZeroEphemeralPublicIdentityStopsBeforeExchangeAndConsumesAttempt() async throws {
        let f = try GSAFixture()
        let identity = Data(repeating: 0, count: ScopedGSAProofAdapter.publicKeyBytes - 1) + Data([1])
        let adapter = f.adapter(clientPublic: identity)
        await expect(.backendFailure, f) {
            try await adapter.verify(f.input, authorization: f.authorization, begin: { _, _ in
                XCTFail("An invalid client value must stay local.")
                return GSAFixture.challenge
            }, complete: { _ in GSAFixture.validServerProof })
        }
        await expect(.userRejected, f) { try await f.verify(adapter) }
        XCTAssertEqual(f.clients.starts, 1)
        XCTAssertEqual(f.clients.proofs, 0)
        XCTAssertEqual(f.clients.keyReads, 0)
        XCTAssertEqual(f.vault.borrowed, 0)
    }

    func testRedundantlyPaddedShortServerValueIsNotReinterpreted() async throws {
        for width in [2, ScopedGSAProofAdapter.publicKeyBytes - 1] {
            let f = try GSAFixture()
            let adapter = f.adapter()
            let value = Data(repeating: 0, count: width - 1) + Data([5])
            await expect(.invalidInput, f) {
                try await adapter.verify(f.input, authorization: f.authorization, begin: { _, _ in
                    .init(profile: .s2k, salt: Data([1]), rounds: 1, publicKey: value)
                }, complete: { _ in GSAFixture.validServerProof })
            }
            XCTAssertEqual(f.vault.borrowed, 0)
            XCTAssertEqual(f.clients.proofs, 0)
        }
    }

    func testMinimumAndGroupWidthServerEncodingsReachTheClientUnchanged() async throws {
        for bytes in [Data([5]), GSAFixture.publicValue] {
            let f = try GSAFixture()
            _ = try await f.adapter().verify(f.input, authorization: f.authorization, begin: { _, _ in
                .init(profile: .s2k, salt: Data([0]), rounds: 1, publicKey: bytes)
            }, complete: { _ in GSAFixture.validServerProof })
            XCTAssertEqual(f.clients.lastPublicKey, bytes)
            XCTAssertEqual(f.clients.lastSaltCount, 1)
            XCTAssertEqual(f.clients.lastRounds, 1)
        }
    }

    func testMalformedPeerValuesRejectBeforeTheVaultAndClientProof() async throws {
        let challenge = GSAFixture.challenge
        let cases: [ScopedGSAProofAdapter.ServerChallenge] = [
            .init(profile: .s2k, salt: Data(), rounds: 1, publicKey: challenge.publicKey),
            .init(profile: .s2k, salt: Data(count: 65), rounds: 1, publicKey: challenge.publicKey),
            .init(profile: .s2k, salt: challenge.salt, rounds: 0, publicKey: challenge.publicKey),
            .init(profile: .s2k, salt: challenge.salt, rounds: ScopedGSAProofAdapter.maximumRounds + 1,
                  publicKey: challenge.publicKey),
            .init(profile: .s2k, salt: challenge.salt, rounds: Int.max, publicKey: challenge.publicKey),
            .init(profile: .s2k, salt: challenge.salt, rounds: 1, publicKey: Data()),
            .init(profile: .s2k, salt: challenge.salt, rounds: 1, publicKey: Data(count: 256)),
            .init(profile: .s2k, salt: challenge.salt, rounds: 1, publicKey: Data(repeating: 255, count: 256)),
            .init(profile: .s2k, salt: challenge.salt, rounds: 1, publicKey: Data(repeating: 1, count: 257))
        ]
        for value in cases {
            let f = try GSAFixture()
            let adapter = f.adapter()
            await expect(.invalidInput, f) {
                try await adapter.verify(f.input, authorization: f.authorization, begin: { _, _ in value },
                    complete: { _ in throw GSASentinel.unexpected })
            }
            XCTAssertEqual(f.vault.borrowed, 0)
            XCTAssertEqual(f.clients.proofs, 0)
        }
        XCTAssertNil(ScopedGSAProofAdapter.PasswordProfile(rawValue: "s2k_future"))
    }

    func testMaximumPeerBoundsPassWithoutReinterpretingThePublicValue() async throws {
        let f = try GSAFixture()
        let adapter = f.adapter()
        let maximum = ScopedGSAProofAdapter.ServerChallenge(profile: .s2kFO,
            salt: Data(repeating: 10, count: ScopedGSAProofAdapter.maximumSaltBytes),
            rounds: ScopedGSAProofAdapter.maximumRounds, publicKey: GSAFixture.challenge.publicKey)
        _ = try await adapter.verify(f.input, authorization: f.authorization, begin: { _, _ in maximum },
            complete: { _ in GSAFixture.validServerProof })
        XCTAssertEqual(f.clients.lastSaltCount, ScopedGSAProofAdapter.maximumSaltBytes)
        XCTAssertEqual(f.clients.lastRounds, ScopedGSAProofAdapter.maximumRounds)
        XCTAssertEqual(f.vault.borrowed, 1)
    }

    func testInvalidDerivationSizeNeverProducesAProof() async throws {
        for size in [0, 31, 33] {
            let f = try GSAFixture()
            let adapter = f.adapter(derive: { _, _ in Data(count: size) })
            await expect(.backendFailure, f) { try await f.verify(adapter) }
            XCTAssertEqual(f.clients.proofs, 0)
            XCTAssertEqual(f.clients.keyReads, 0)
        }
    }

    func testMalformedAndWrongServerProofNeverLendKey() async throws {
        for proof in [Data(), Data(count: 31), Data(count: 33), Data(repeating: 5, count: 32)] {
            let f = try GSAFixture()
            let adapter = f.adapter()
            await expect(proof.count == 32 ? .integrityFailure : .invalidInput, f) {
                try await adapter.verify(f.input, authorization: f.authorization,
                    begin: { _, _ in GSAFixture.challenge }, complete: { _ in proof })
            }
            XCTAssertEqual(f.vault.borrowed, 1)
            XCTAssertEqual(f.clients.keyReads, proof.count == 32 ? 1 : 0)
        }
    }

    func testCompletedAndRejectedAttemptsCannotBeReplayed() async throws {
        let good = try GSAFixture()
        let successful = good.adapter()
        _ = try await good.verify(successful)
        await expect(.userRejected, good) { try await good.verify(successful) }
        XCTAssertEqual(good.clients.starts, 1)
        XCTAssertEqual(good.vault.borrowed, 1)

        let bad = try GSAFixture()
        let rejected = bad.adapter()
        await expect(.integrityFailure, bad) { try await bad.verify(rejected, proof: Data(count: 32)) }
        await expect(.userRejected, bad) { try await bad.verify(rejected) }
        XCTAssertEqual(bad.clients.starts, 1)
        XCTAssertEqual(bad.vault.borrowed, 1)
    }

    func testCancellationAfterChallengePreventsPasswordBorrowAndRepeatingTheAttempt() async throws {
        let f = try GSAFixture()
        let adapter = f.adapter()
        let cancelled = Task {
            await expect(.cancelled, f) {
                try await adapter.verify(f.input, authorization: f.authorization, begin: { _, _ in
                    await Task.yield()
                    withUnsafeCurrentTask { $0?.cancel() }
                    return GSAFixture.challenge
                }, complete: { _ in throw GSASentinel.unexpected })
            }
        }
        await cancelled.value
        await expect(.userRejected, f) { try await f.verify(adapter) }
        XCTAssertEqual(f.clients.starts, 1)
        XCTAssertEqual(f.vault.borrowed, 0)
    }

    func testDeadlineAndProviderChangesAfterCompletionPreventKeyRelease() async throws {
        let expired = try GSAFixture()
        let timed = expired.adapter()
        await expect(.deadlineExceeded, expired) {
            try await timed.verify(expired.input, authorization: expired.authorization, begin: { _, _ in GSAFixture.challenge },
                complete: { _ in
                    expired.clock.advance(to: expired.input.deadline.instant)
                    return GSAFixture.validServerProof
                })
        }
        XCTAssertEqual(expired.clients.keyReads, 0)

        let f = try GSAFixture()
        let state = GSAProviderState(f.input.providerPolicy)
        let adapter = f.adapter(current: { _ in (f.input.scope, await state.provider) })
        let changed = try ProviderPolicyReference(providerID: f.input.providerPolicy.providerID, revision: .init(rawValue: 4))
        await expect(.staleGeneration, f) {
            try await adapter.verify(f.input, authorization: f.authorization, begin: { _, _ in GSAFixture.challenge },
                complete: { _ in
                    await state.update(changed)
                    return GSAFixture.validServerProof
                })
        }
        XCTAssertEqual(f.clients.keyReads, 0)
    }

    func testWrongVaultAuthorityAndUnavailableBorrowDoNotSubmitClientProof() async throws {
        let f = try GSAFixture()
        let other = try GSAFixture()
        let adapter = f.adapter()
        await expect(.userRejected, f) {
            try await adapter.verify(f.input, authorization: other.authorization,
                begin: { _, _ in throw GSASentinel.unexpected }, complete: { _ in throw GSASentinel.unexpected })
        }
        XCTAssertEqual(f.clients.starts, 0)

        f.vault.failBorrow()
        await expect(.unavailable, f) { try await f.verify(adapter) }
        XCTAssertEqual(f.clients.proofs, 0)
        XCTAssertEqual(f.clients.keyReads, 0)
        XCTAssertEqual(f.vault.borrowed, 0)
    }

    func testCancellationOrExpiryDuringDerivationStopsBeforeClientProof() async throws {
        let f = try GSAFixture()
        let adapter = f.adapter(derive: { _, _ in
            f.clock.advance(to: f.input.deadline.instant)
            return Data(repeating: 1, count: 32)
        })
        await expect(.deadlineExceeded, f) { try await f.verify(adapter) }
        XCTAssertEqual(f.clients.proofs, 0)
        XCTAssertEqual(f.clients.keyReads, 0)
    }

    private func expect(_ code: FailureCode, _ fixture: GSAFixture,
                        _ body: () async throws -> ScopedGSAProofAdapter.VerifiedSession,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await body()
            XCTFail("Expected a typed failure.", file: file, line: line)
        } catch let problem as Failure {
            XCTAssertEqual(problem.code, code, file: file, line: line)
            if let operation = problem.operationID { XCTAssertEqual(operation, fixture.input.operation.operationID) }
            XCTAssertFalse(String(describing: problem).contains("private-fixture"))
            XCTAssertFalse(String(reflecting: problem).contains("privateSentinel"))
        } catch {
            XCTFail("Expected an account Failure.", file: file, line: line)
        }
    }
}

struct GSAFixture: Sendable {
    static let publicValue = Data(repeating: 0, count: 255) + Data([5])
    static let key = Data(repeating: 12, count: 32)
    static let clientProof = Data(repeating: 51, count: 32)
    static let validServerProof = Data(CryptoKit.SHA256.hash(data: publicValue + clientProof + key))
    static let challenge = ScopedGSAProofAdapter.ServerChallenge(profile: .s2k, salt: Data(repeating: 31, count: 16),
                                                                 rounds: 20_000, publicKey: publicValue)

    let input: LoginInput
    let authorization: VaultScope
    let vault: GSAFixtureVault
    let clients = GSAClientWitness()
    let clock = GSAFixtureClock()

    init() throws {
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        let scope = try AccountTeamScope(installationID: .init(UUID()), accountID: .init(UUID()),
                                         accountGeneration: .init(rawValue: 3), sessionGeneration: .init(rawValue: 2))
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 600))
        let handle = SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .accounts, purpose: .accountCredential,
                                 operation: operation, scope: scope.scope, generations: scope.generations, deadline: deadline)
        let provider = try ProviderPolicyReference(providerID: .init(rawValue: "private-fixture-provider"), revision: .init(rawValue: 3))
        input = try LoginInput(operation: operation, scope: scope,
            emailLocator: AccountEmailLocator(rawValue: "private-fixture@example.invalid"), password: handle,
            providerPolicy: provider, deadline: deadline, interactionPolicy: .foreground)
        authorization = try VaultScope(owner: .accounts, operation: operation, scope: scope.scope,
            generations: scope.generations, allowedActions: [.borrow], allowedPurposes: [.accountCredential], deadline: deadline)
        vault = GSAFixtureVault(expected: handle, authorization: authorization)
    }

    func adapter(clientPublic: Data = GSAFixture.publicValue,
                 current: ScopedGSAProofAdapter.CurrentAuthority? = nil,
                 derive: @escaping ScopedGSAProofAdapter.PasswordDerivation = { _, _ in Data(repeating: 1, count: 32) })
        -> ScopedGSAProofAdapter {
        .init(vault: vault, current: current ?? { @Sendable _ in (input.scope, input.providerPolicy) },
              clock: clock, makeClient: { GSAFixtureClient(witness: clients, publicValue: clientPublic) }, derivePassword: derive)
    }

    func verify(_ adapter: ScopedGSAProofAdapter, proof: Data = GSAFixture.validServerProof) async throws
        -> ScopedGSAProofAdapter.VerifiedSession {
        try await adapter.verify(input, authorization: authorization, begin: { publicValue, modes in
            guard publicValue == Self.publicValue, modes == [.s2k, .s2kFO] else { throw GSASentinel.unexpected }
            return Self.challenge
        }, complete: { clientProof in
            guard clientProof == Self.clientProof else { throw GSASentinel.unexpected }
            return proof
        })
    }
}

final class GSAFixtureVault: VaultSecretInputAccess, @unchecked Sendable {
    private let expected: SecretInput
    private let authorization: VaultScope
    private let lock = NSLock()
    private var count = 0
    private var failure = false

    init(expected: SecretInput, authorization: VaultScope) {
        self.expected = expected
        self.authorization = authorization
    }

    var borrowed: Int { lock.withLock { count } }
    func failBorrow() { lock.withLock { failure = true } }

    func withSecretInput(_ input: SecretInput, authorization: VaultScope, at now: MonotonicInstant,
                         using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void) throws {
        let admitted = lock.withLock {
            guard !failure, count == 0, input == expected, authorization == self.authorization,
                  !input.deadline.isExpired(at: now) else { return false }
            count += 1
            return true
        }
        guard admitted else { throw GSASentinel.privateSentinel }
        var bytes = Data("private-fixture-password".utf8)
        defer { bytes.resetBytes(in: bytes.startIndex..<bytes.endIndex) }
        try bytes.withUnsafeBytes { try body($0, .init(issuer: input.issuer)) }
    }
}

final class GSAFixtureClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time = MonotonicInstant(uptimeNanoseconds: 5)
    func now() -> MonotonicInstant { lock.withLock { time } }
    func advance(to next: MonotonicInstant) { lock.withLock { time = next } }
}

final class GSAClientWitness: @unchecked Sendable {
    private let lock = NSLock()
    private var seenStarts = 0
    private var seenKeys = 0
    private var challenges: [ScopedGSAProofAdapter.ServerChallenge] = []
    var starts: Int { lock.withLock { seenStarts } }
    var keyReads: Int { lock.withLock { seenKeys } }
    var proofs: Int { lock.withLock { challenges.count } }
    var lastPublicKey: Data? { lock.withLock { challenges.last?.publicKey } }
    var lastSaltCount: Int? { lock.withLock { challenges.last?.salt.count } }
    var lastRounds: Int? { lock.withLock { challenges.last?.rounds } }

    func started() { lock.withLock { seenStarts += 1 } }
    func readKey() { lock.withLock { seenKeys += 1 } }
    func used(_ challenge: ScopedGSAProofAdapter.ServerChallenge) { lock.withLock { challenges.append(challenge) } }
}

private final class GSAFixtureClient: ScopedGSAProofAdapter.Client {
    private let witness: GSAClientWitness

    private let publicValue: Data

    init(witness: GSAClientWitness, publicValue: Data) {
        self.witness = witness
        self.publicValue = publicValue
    }

    func begin() -> Data? {
        witness.started()
        return publicValue
    }

    func respond(username: String, passwordKey: Data, challenge: ScopedGSAProofAdapter.ServerChallenge) -> Data? {
        witness.used(challenge)
        return GSAFixture.clientProof
    }

    func sessionKey() -> Data? {
        witness.readKey()
        return GSAFixture.key
    }
}

private actor GSAProviderState {
    private(set) var provider: ProviderPolicyReference
    init(_ provider: ProviderPolicyReference) { self.provider = provider }
    func update(_ provider: ProviderPolicyReference) { self.provider = provider }
}

enum GSASentinel: Error { case unexpected, privateSentinel }
