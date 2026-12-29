import ByStoreDomain
@testable import ByStoreInfrastructure
import CryptoKit
import Foundation
import OpenSSLCrypto
import XCTest

@MainActor
final class AuthenticationVectorsTests: XCTestCase {
    func testIndependentPasswordDerivationVectors() throws {
        for profile in ScopedGSAProofAdapter.PasswordProfile.allCases {
            let input = IndependentGSAPeer.challenge(profile: profile, publicKey: Data([2]))
            let expected = IndependentGSAPeer.passwordKey(profile)
            let derived = Data("private-fixture-password".utf8).withUnsafeBytes {
                ScopedGSAProofAdapter.derivePinnedPassword($0, input)
            }
            XCTAssertEqual(derived, expected)
        }
    }

    func testPinnedS2KClientAgreesWithIndependentPeer() async throws {
        try await checkTranscript(.s2k)
    }

    func testPinnedS2KFOClientAgreesWithIndependentPeer() async throws {
        try await checkTranscript(.s2kFO)
    }

    func testPinnedClientRejectsCorruptedPeerProof() async throws {
        let f = try GSAFixture()
        let adapter = ScopedGSAProofAdapter(vault: f.vault, current: { _ in (f.input.scope, f.input.providerPolicy) },
                                           clock: f.clock)
        let peer = GSALabExchange(profile: .s2kFO, corruptProof: true)
        do {
            _ = try await adapter.verify(f.input, authorization: f.authorization, begin: { publicValue, _ in
                try await peer.begin(publicValue, username: f.input.emailLocator.rawValue)
            }, complete: { try await peer.complete($0) })
            XCTFail("A corrupted server proof yielded a verified key.")
        } catch let problem as Failure {
            XCTAssertEqual(problem.code, .integrityFailure)
        }
        let completed = await peer.completed
        XCTAssertTrue(completed)
        XCTAssertEqual(f.vault.borrowed, 1)
    }

    private func checkTranscript(_ profile: ScopedGSAProofAdapter.PasswordProfile) async throws {
        let f = try GSAFixture()
        let adapter = ScopedGSAProofAdapter(vault: f.vault, current: { _ in (f.input.scope, f.input.providerPolicy) },
                                           clock: f.clock)
        let peer = GSALabExchange(profile: profile)
        let verified = try await adapter.verify(f.input, authorization: f.authorization, begin: { publicValue, profiles in
            guard profiles == [.s2k, .s2kFO] else { throw GSALabFailure.invalidTranscript }
            return try await peer.begin(publicValue, username: f.input.emailLocator.rawValue)
        }, complete: { try await peer.complete($0) })
        let independent = await peer.expectedKey
        XCTAssertNotNil(independent)
        let actual = try verified.withKey(operation: f.input.operation, scope: f.input.scope,
            provider: f.input.providerPolicy, at: f.clock.now(), { Data($0) })
        XCTAssertEqual(actual, independent)
        XCTAssertEqual(f.vault.borrowed, 1)
    }
}

/// Synthetic server fixture. The client always uses the independently selected library implementation.
private actor GSALabExchange {
    let profile: ScopedGSAProofAdapter.PasswordProfile
    let corruptProof: Bool
    private var transcript: IndependentGSAPeer?
    private(set) var completed = false
    var expectedKey: Data? { transcript?.key }

    init(profile: ScopedGSAProofAdapter.PasswordProfile, corruptProof: Bool = false) {
        self.profile = profile
        self.corruptProof = corruptProof
    }

    func begin(_ publicKey: Data, username: String) throws -> ScopedGSAProofAdapter.ServerChallenge {
        guard transcript == nil else { throw GSALabFailure.invalidTranscript }
        let staged = try IndependentGSAPeer(clientPublic: publicKey, username: username, profile: profile)
        transcript = staged
        return IndependentGSAPeer.challenge(profile: profile, publicKey: staged.serverPublic)
    }

    func complete(_ clientProof: Data) throws -> Data {
        guard let transcript, !completed, clientProof == transcript.clientProof else {
            throw GSALabFailure.invalidTranscript
        }
        completed = true
        var proof = transcript.serverProof
        if corruptProof { proof[proof.startIndex] ^= 0x80 }
        return proof
    }
}

private struct IndependentGSAPeer: Sendable {
    let serverPublic: Data
    let key: Data
    let clientProof: Data
    let serverProof: Data

    private static let salt = Data(UInt8(0)..<UInt8(16))
    private static let rounds = 1_000

    static func challenge(profile: ScopedGSAProofAdapter.PasswordProfile, publicKey: Data) -> ScopedGSAProofAdapter.ServerChallenge {
        .init(profile: profile, salt: salt, rounds: rounds, publicKey: publicKey)
    }

    static func passwordKey(_ profile: ScopedGSAProofAdapter.PasswordProfile) -> Data {
        // Independent Python/OpenSSL PBKDF2-HMAC-SHA256 readback for the synthetic password and salt.
        switch profile {
        case .s2k: decode("5f713681ca3e5480850473a4f66f914ce1a0506b66f3bef9f7e9ba7168c64f72")
        case .s2kFO: decode("daa6ff834367ed702b22b9938ab8e9635e6654805c827570f299d2ad1bd8cda2")
        }
    }

    init(clientPublic: Data, username: String, profile: ScopedGSAProofAdapter.PasswordProfile) throws {
        guard let group = SRP_get_default_gN("2048"), clientPublic.count == 256,
              let n = group.pointee.N, let g = group.pointee.g, let context = BN_CTX_new() else {
            throw GSALabFailure.invalidTranscript
        }
        defer { BN_CTX_free(context) }
        let nBytes = try Self.padded(n)
        let gBytes = try Self.padded(g)
        let a = try GSAInteger(clientPublic)
        let verifier = try GSAInteger()
        let x = try GSAInteger(Self.hash(Self.salt + Self.hash(Data([0x3A]) + Self.passwordKey(profile))))
        let multiplier = try GSAInteger(Self.hash(nBytes + gBytes))
        let peerSecret = try GSAInteger(Data("synthetic-server-exponent".utf8))
        let publicTerm = try GSAInteger()
        let multiplierTerm = try GSAInteger()
        let b = try GSAInteger()
        guard BN_mod_exp(verifier.value, g, x.value, n, context) == 1,
              BN_mod_exp(publicTerm.value, g, peerSecret.value, n, context) == 1,
              BN_mod_mul(multiplierTerm.value, multiplier.value, verifier.value, n, context) == 1,
              BN_mod_add(b.value, publicTerm.value, multiplierTerm.value, n, context) == 1 else {
            throw GSALabFailure.invalidTranscript
        }
        serverPublic = try Self.padded(b.value)

        let scrambling = try GSAInteger(Self.hash(clientPublic + serverPublic))
        let verifierTerm = try GSAInteger()
        let preSecret = try GSAInteger()
        let secret = try GSAInteger()
        guard BN_mod_exp(verifierTerm.value, verifier.value, scrambling.value, n, context) == 1,
              BN_mod_mul(preSecret.value, a.value, verifierTerm.value, n, context) == 1,
              BN_mod_exp(secret.value, preSecret.value, peerSecret.value, n, context) == 1 else {
            throw GSALabFailure.invalidTranscript
        }
        key = try Self.hash(Self.padded(secret.value))
        let groupBinding = Data(zip(Self.hash(nBytes), Self.hash(gBytes)).map { $0.0 ^ $0.1 })
        let userBinding = Self.hash(Data(username.utf8))
        clientProof = Self.hash(groupBinding + userBinding + Self.salt + clientPublic + serverPublic + key)
        serverProof = Self.hash(clientPublic + clientProof + key)
    }

    private static func padded(_ number: OpaquePointer) throws -> Data {
        var encoded = Data(count: 256)
        let count = encoded.withUnsafeMutableBytes { BN_bn2binpad(number, $0.bindMemory(to: UInt8.self).baseAddress, 256) }
        guard count == encoded.count else { throw GSALabFailure.invalidTranscript }
        return encoded
    }

    private static func hash(_ input: Data) -> Data { Data(CryptoKit.SHA256.hash(data: input)) }

    private static func decode(_ hex: String) -> Data {
        let chars = Array(hex)
        return Data(stride(from: 0, to: chars.count, by: 2).map { UInt8(String(chars[$0...$0 + 1]), radix: 16)! })
    }
}

/// BIGNUM allocation using the existing OpenSSL library for the independent test peer.
private final class GSAInteger {
    let value: OpaquePointer

    init(_ bytes: Data? = nil) throws {
        let integer: OpaquePointer?
        if let bytes {
            integer = bytes.withUnsafeBytes { BN_bin2bn($0.bindMemory(to: UInt8.self).baseAddress, Int32(bytes.count), nil) }
        } else {
            integer = BN_new()
        }
        guard let integer else { throw GSALabFailure.invalidTranscript }
        value = integer
    }

    deinit { BN_clear_free(value) }
}

private enum GSALabFailure: Error { case invalidTranscript }
