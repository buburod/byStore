import ByStoreDomain
import CryptoKit
import Foundation
@testable import ByStoreInfrastructure
import XCTest

final class BSTIDN0003Tests: XCTestCase {
    func testIndependentOpenSSLVectorsAuthenticateEveryKindAndBothIterationBoundaries() throws {
        for (index, vector) in Self.vectors.enumerated() {
            let kind = try XCTUnwrap(BSTXCodec.Kind(rawValue: UInt8(index + 1)))
            let decoded = try BSTXCodec.open(try XCTUnwrap(Data(base64Encoded: vector)), expectedKind: kind,
                                            passwordUTF8: Self.password, context: context())
            XCTAssertEqual(decoded, Self.fixturePayload(kind))
        }
    }

    func testSystemSealWritesExactHeaderAndIndependentReaderCanVerifyItsCiphertext() throws {
        var emitted: [[String: String]] = []
        for kind in BSTXCodec.Kind.allCases {
            let payload = Self.fixturePayload(kind)
            let first = try BSTXCodec.seal(payload, kind: kind, passwordUTF8: Self.password, context: context())
            let second = try BSTXCodec.seal(payload, kind: kind, passwordUTF8: Self.password, context: context())
            XCTAssertEqual(Array(first.prefix(11)), [0x42, 0x53, 0x54, 0x58, 0, 1, kind.rawValue, 0, 9, 0x27, 0xC0])
            XCTAssertEqual(Array(first[39..<47]), [0, 0, 0, 0, 0, 0, 0, UInt8(payload.count)])
            XCTAssertEqual(first.count, 47 + payload.count + 16)
            XCTAssertNotEqual(first[11..<27], second[11..<27])
            XCTAssertNotEqual(first[27..<39], second[27..<39])
            XCTAssertEqual(try BSTXCodec.open(first, expectedKind: kind, passwordUTF8: Self.password, context: context()), payload)
            emitted.append(["envelope": first.base64EncodedString()])
        }
        if let location = ProcessInfo.processInfo.environment["BYSTORE_BSTX_FIXTURE_OUTPUT"] {
            try JSONEncoder().encode(emitted).write(to: URL(fileURLWithPath: location), options: .withoutOverwriting)
        }
    }

    func testTagCiphertextNonceSaltKindAndAllowedIterationTamperingCannotAuthenticate() throws {
        let input = try XCTUnwrap(Data(base64Encoded: Self.vectors[0]))
        for byte in [10, 11, 27, BSTXCodec.headerBytes, input.count - 1] {
            var changed = input
            changed[byte] ^= 1
            expect(.integrityFailure) { _ = try BSTXCodec.open(changed, expectedKind: .identity,
                                                              passwordUTF8: Self.password, context: context()) }
        }
        var changedKind = input
        changedKind[6] = BSTXCodec.Kind.account.rawValue
        expect(.integrityFailure) { _ = try BSTXCodec.open(changedKind, expectedKind: .account,
                                                          passwordUTF8: Self.password, context: context()) }
    }

    func testUntrustedHeaderRejectsWrongKindVersionLengthOrKDFBeforeDerivation() throws {
        let input = try XCTUnwrap(Data(base64Encoded: Self.vectors[1]))
        let clock = LimitedBSTXClock(allowedReads: 1)
        let attempt = try context(clock)
        for (position, byte) in [(0, 0), (5, 2), (6, 0), (7, 0xff), (39, 0xff), (46, 0xff)] {
            var changed = input
            changed[position] = UInt8(byte)
            expect(.invalidInput) { _ = try BSTXCodec.open(changed, expectedKind: .account, passwordUTF8: Self.password,
                                                           context: context(LimitedBSTXClock(allowedReads: 1))) }
        }
        for rounds in [UInt32(99_999), 2_000_001] {
            var changed = input
            changed.replaceSubrange(7..<11, with: [UInt8(truncatingIfNeeded: rounds >> 24), UInt8(truncatingIfNeeded: rounds >> 16),
                                                   UInt8(truncatingIfNeeded: rounds >> 8), UInt8(truncatingIfNeeded: rounds)])
            expect(.invalidInput) { _ = try BSTXCodec.open(changed, expectedKind: .account, passwordUTF8: Self.password,
                                                           context: context(LimitedBSTXClock(allowedReads: 1))) }
        }
        expect(.invalidInput) { _ = try BSTXCodec.open(input, expectedKind: .identity, passwordUTF8: Self.password, context: attempt) }
        XCTAssertEqual(clock.readCount, 1)
    }

    func testOpaquePlaintextLegacyShapeTruncationAndTrailingBytesAreRejected() throws {
        let original = try XCTUnwrap(Data(base64Encoded: Self.vectors[1]))
        for unsupported in [Data(), Data(repeating: 0, count: 100), Data("{\"password\":\"private-bstx\"}".utf8),
                            original.dropLast(), original + Data([0]), original.prefix(46)] {
            expect(.invalidInput) { _ = try BSTXCodec.open(unsupported, expectedKind: .account,
                                                            passwordUTF8: Self.password, context: context()) }
        }

        // Foundation Data slices retain their original indices. The frame reader must honor those
        // indices while the AAD still consists of only the exact 47 header bytes.
        let stored = Data([17, 18]) + original
        let slice = stored.dropFirst(2)
        XCTAssertEqual(try BSTXCodec.open(slice, expectedKind: .account, passwordUTF8: Self.password, context: context()),
                       Self.fixturePayload(.account))
    }

    func testPasswordBytesAreExactBoundedUTF8WithoutImplicitNormalizationOrNULTruncation() throws {
        let independent = try XCTUnwrap(Data(base64Encoded: Self.vectors[0]))
        for wrong in [Data("BSTX-é\u{0}終".utf8), Data("BSTX-e\u{301}".utf8), Data("different-secret".utf8)] {
            expect(.integrityFailure) { _ = try BSTXCodec.open(independent, expectedKind: .identity, passwordUTF8: wrong,
                                                               context: context()) }
        }
        for invalid in [Data(), Data([0xC0, 0x80]), Data(repeating: 65, count: 1025)] {
            expect(.invalidInput) { _ = try BSTXCodec.open(independent, expectedKind: .identity, passwordUTF8: invalid,
                                                            context: context(LimitedBSTXClock(allowedReads: 1))) }
            expect(.invalidInput) { _ = try BSTXCodec.seal(Data(), kind: .identity, passwordUTF8: invalid,
                                                            context: context(LimitedBSTXClock(allowedReads: 1))) }
        }
        let maximum = Data(repeating: 65, count: 1024)
        let sealed = try BSTXCodec.seal(Data([1]), kind: .identity, passwordUTF8: maximum, context: context())
        XCTAssertEqual(try BSTXCodec.open(sealed, expectedKind: .identity, passwordUTF8: maximum, context: context()), Data([1]))
    }

    func testPerKindSizeBoundsApplyBeforeLoadingCiphertextOrRunningKDF() throws {
        XCTAssertEqual(BSTXCodec.Kind.identity.maximumCiphertextBytes, 64 * 1024 * 1024)
        XCTAssertEqual(BSTXCodec.Kind.account.maximumCiphertextBytes, 64 * 1024 * 1024)
        XCTAssertEqual(BSTXCodec.Kind.backupKeyMetadata.maximumCiphertextBytes, 64 * 1024 * 1024)
        let limit = BSTXCodec.Kind.pairing.maximumCiphertextBytes
        XCTAssertEqual(limit, 1024 * 1024)
        let payload = Data(repeating: 47, count: limit)
        let sealed = try BSTXCodec.seal(payload, kind: .pairing, passwordUTF8: Self.password, context: context())
        XCTAssertEqual(try BSTXCodec.open(sealed, expectedKind: .pairing, passwordUTF8: Self.password, context: context()), payload)
        expect(.invalidInput) { _ = try BSTXCodec.seal(payload + Data([0]), kind: .pairing, passwordUTF8: Self.password,
                                                        context: context(LimitedBSTXClock(allowedReads: 1))) }
        expect(.invalidInput) { _ = try BSTXCodec.open(sealed + Data([0]), expectedKind: .pairing, passwordUTF8: Self.password,
                                                        context: context(LimitedBSTXClock(allowedReads: 1))) }
    }

    func testDeadlineAndCancellationDiscardResultsWithoutStartingAnotherCryptographicStep() async throws {
        let input = try XCTUnwrap(Data(base64Encoded: Self.vectors[0]))
        for allowedReads in [0, 2, 3] {
            expect(.deadlineExceeded) { _ = try BSTXCodec.open(input, expectedKind: .identity, passwordUTF8: Self.password,
                                                                context: context(LimitedBSTXClock(allowedReads: allowedReads))) }
            expect(.deadlineExceeded) { _ = try BSTXCodec.seal(Data([1]), kind: .identity, passwordUTF8: Self.password,
                                                                context: context(LimitedBSTXClock(allowedReads: allowedReads))) }
        }
        let gate = BSTXTestGate()
        let attempt = try context()
        let task = Task {
            await gate.park()
            return try BSTXCodec.open(input, expectedKind: .identity, passwordUTF8: Self.password, context: attempt)
        }
        await gate.waitUntilParked()
        task.cancel()
        await gate.release()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(failure.effectCertainty, .cancelled)
        }
    }

    func testFailureDiagnosticsPreserveTypedClassificationAndOmitPrivateFixtureContent() throws {
        let password = Data("private-bstx-passphrase".utf8)
        let payload = Data("private-bstx-payload".utf8)
        let attempt = try context()
        let input = try BSTXCodec.seal(payload, kind: .account, passwordUTF8: password, context: attempt)
        do {
            _ = try BSTXCodec.open(input, expectedKind: .account, passwordUTF8: Data("private-bstx-wrong".utf8), context: attempt)
            XCTFail("Expected authentication refusal")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
            XCTAssertEqual(failure.operationID, attempt.operation.operationID)
            XCTAssertEqual(failure.attemptID, attempt.operation.attemptID)
            XCTAssertEqual(failure.scope, attempt.scope)
            for value in [String(describing: failure), String(reflecting: failure), String(reflecting: attempt)] {
                XCTAssertFalse(value.contains("private-bstx"))
                XCTAssertFalse(value.contains(attempt.operation.operationID.rawValue.uuidString))
            }
        }
    }

    private func expect(_ code: FailureCode, _ work: () throws -> Void) {
        XCTAssertThrowsError(try work()) { error in
            XCTAssertEqual((error as? Failure)?.code, code)
        }
    }

    private func context(_ clock: any MonotonicClock = LimitedBSTXClock()) throws -> BSTXCodec.Context {
        let operation = OperationIdentity(operationID: .init(UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 1))),
                                          attemptID: .init(UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 2))))
        let scope = try Scope(installationID: .init(UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 3))))
        return BSTXCodec.Context(operation: operation, scope: scope, deadline: .init(instant: .init(uptimeNanoseconds: 20)),
                                 clock: clock)
    }

    private static let password = Data([0x42, 0x53, 0x54, 0x58, 0x2d, 0x65, 0xcc, 0x81, 0x00, 0xe7, 0xb5, 0x82])

    // Synthetic opaque bytes, independently sealed by the Node.js/OpenSSL vector generator.
    private static let vectors: [String] = [
        "QlNUWAABAQABhqAQERITFBUWFxgZGhscHR4fUFFSU1RVVldYWVpbAAAAAAAAAAeh/bAPDPcSVJ0AOAY9ulgquwYbjp86Tg==",
        "QlNUWAABAgAJJ8AgISIjJCUmJygpKissLS4vYGFiY2RlZmdoaWprAAAAAAAAAAe7AW9M4Jq1OK5KvFkG3PH5iVxTIjLTbw==",
        "QlNUWAABAwAehIAwMTIzNDU2Nzg5Ojs8PT4/cHFyc3R1dnd4eXp7AAAAAAAAAAdxVxzwItaLxukmT+Ubr0RirnvDbudsPg==",
        "QlNUWAABBAAJJ8BAQUJDREVGR0hJSktMTU5PgIGCg4SFhoeIiYqLAAAAAAAAAAdYQR7SC0KGhQ7mGqMDGZzU6nuJ8gVmNQ==",
    ]

    private static func fixturePayload(_ kind: BSTXCodec.Kind) -> Data {
        Data([0x00, 0xff, kind.rawValue, 0x42, 0x53, 0x54, 0x58])
    }
}

private final class LimitedBSTXClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private let allowedReads: Int
    private var reads = 0

    init(allowedReads: Int = .max) { self.allowedReads = allowedReads }
    var readCount: Int { lock.withLock { reads } }
    func now() -> MonotonicInstant {
        lock.withLock {
            reads += 1
            return .init(uptimeNanoseconds: reads <= allowedReads ? 10 : 20)
        }
    }
}

private actor BSTXTestGate {
    private var hold: CheckedContinuation<Void, Never>?
    private var watcher: CheckedContinuation<Void, Never>?

    func park() async {
        await withCheckedContinuation { pending in
            hold = pending
            watcher?.resume()
            watcher = nil
        }
    }

    func waitUntilParked() async {
        if hold != nil { return }
        await withCheckedContinuation { watcher = $0 }
    }

    func release() {
        hold?.resume()
        hold = nil
    }
}

extension BSTIDN0003Tests {
    func testIndependentTypedPayloadsCoverAllKindsOptionalAssociationsAndExactBytes() throws {
        var emitted: [[String: String]] = []
        for fixture in Self.typedVectors {
            let input = try XCTUnwrap(Data(base64Encoded: fixture.envelope))
            let payload = try BSTXCodec.openPayload(input, expectedKind: fixture.kind, passwordUTF8: Self.password,
                                                    context: context())
            XCTAssertEqual(payload.kind, fixture.kind)
            switch payload {
            case .identity(let identity):
                try assertSyntheticIdentity(identity)
            case .account(let account):
                XCTAssertEqual(account.email.rawValue, "synthetic-bstx-account@example.invalid")
                if fixture.name == "account-identity-adi" {
                    XCTAssertEqual(account.applePassword.map { Array($0.utf8) }, Array("fake-Apple-e\u{301}\u{0}終".utf8))
                    try assertSyntheticIdentity(XCTUnwrap(account.identity))
                    let provider = try XCTUnwrap(account.providerState)
                    XCTAssertEqual(provider.adiState?.identifier, "separate-fake-adi-id")
                    XCTAssertEqual(provider.adiState?.blob, Data([0, 0xff, 2, 1]))
                } else {
                    XCTAssertNil(account.identity)
                    XCTAssertNil(account.applePassword)
                    XCTAssertNil(account.providerState?.adiState)
                }
                if fixture.name == "account-minimal" {
                    XCTAssertNil(account.providerState)
                } else if fixture.name == "account-local-no-adi" {
                    XCTAssertEqual(account.providerState?.providerID.rawValue, "local:bstx-test")
                    XCTAssertEqual(account.providerState?.mode, .local)
                    XCTAssertNil(account.providerState?.endpoint)
                } else {
                    XCTAssertEqual(account.providerState?.providerID.rawValue, "registry:bstx-remote-test")
                    XCTAssertEqual(account.providerState?.mode, .remote)
                    XCTAssertEqual(account.providerState?.endpoint?.url.absoluteString, "https://anisette.example.invalid/v3")
                }
            case .backupKeyMetadata(let backup):
                XCTAssertEqual(backup.backup.recordID.rawValue.uuidString.lowercased(), "ed8c92a1-7c50-4a2d-b3c6-11f23487a9f1")
                XCTAssertEqual(backup.dataKey.withUnsafeBytes { Array($0) }, Array(0...31))
                XCTAssertEqual(backup.headerDigest.bytes.base64EncodedString(), "MMhIQhsAnHtV3BFmnNCxFNiupD7q+nor75z1FWlCNA0=")
                XCTAssertEqual(backup.backup.manifestDigest.digest.bytes.base64EncodedString(), "1mVNdu8oZjVArHGcdHVK6ivBBXPi56MnJCjX+Bl43Q4=")
            case .pairing(let pairing):
                XCTAssertEqual(pairing.liveIdentifier.rawValue, "synthetic-bstx-peer")
                XCTAssertEqual(pairing.publicKey.digest.bytes.base64EncodedString(), "vwfqyDGalPYh2cNHSit+bke4vIkQYtSHNAvHzmy5Qkc=")
                let lockdown = fixture.name == "pairing-lockdown"
                XCTAssertEqual(pairing.protocolKind, lockdown ? .lockdown : .remotePairing)
                XCTAssertEqual(pairing.record, Data([0, 0xff, 3, lockdown ? 0 : 1]))
            }
            for representation in [String(describing: payload), String(reflecting: payload)] {
                XCTAssertFalse(representation.contains("synthetic-bstx"))
                XCTAssertFalse(representation.contains("separate-fake-adi"))
                XCTAssertFalse(representation.contains("fake-Apple"))
            }
            let output = try BSTXCodec.seal(payload, passwordUTF8: Self.password, context: context(),
                                            consentToIncludeApplePassword: fixture.name == "account-identity-adi")
            emitted.append(["name": fixture.name, "envelope": output.base64EncodedString()])
        }
        if let location = ProcessInfo.processInfo.environment["BYSTORE_BSTX_TYPED_FIXTURE_OUTPUT"] {
            try JSONEncoder().encode(emitted).write(to: URL(fileURLWithPath: location), options: .withoutOverwriting)
        }
    }

    func testAuthenticatedEnvelopeDoesNotOverrideStrictTypedSchema() throws {
        let invalid = [
            #"{"version":1,"email":"synthetic@example.invalid","private-token":"BSTX-secret-sentinel"}"#,
            #"{"\u0076ersion":1,"version":1,"email":"synthetic@example.invalid"}"#,
            #"{"version":1,"email":"synthetic@example.invalid","identity":null}"#,
            #"{"version":1,"email":"synthetic@example.invalid","identity":{}}"#,
            #"{"version":1,"email":"synthetic@example.invalid","applePassword":123}"#,
            #"{"version":1,"email":"synthetic@example.invalid","providerState":{"providerID":"x","mode":"local","mode":"remote"}}"#,
            #"{"version":1,"email":"synthetic@example.invalid","applePassword":""}"#,
            #"{"version":2,"email":"synthetic@example.invalid"}"#,
            #"{"version":true,"email":"synthetic@example.invalid"}"#,
            #"{"version":1.0,"email":"synthetic@example.invalid"}"#,
            #"{"version":"1","email":"synthetic@example.invalid"}"#,
            #"{"version":1e0,"email":"synthetic@example.invalid"}"#,
            #"{"version":1,"email":"not-a-login"}"#,
            #"{"version":1,"email":"synthetic@example.invalid"} {}"#,
            #"{"version":1,"email":"invalid\uDEAD@example.invalid"}"#,
            #"{"version":1,"email":"synthetic@example.invalid","identity":{"nested":{"more":{"data":"unsupported"}}}}"#,
        ].map { Data($0.utf8) }
        let brokenUTF8 = Data(#"{"version":1,"email":""#.utf8) + Data([0xc0, 0x80]) + Data(#""}"#.utf8)
        let attempt = try context()
        for plaintext in invalid + [brokenUTF8] {
            let authenticated = try BSTXCodec.seal(plaintext, kind: .account, passwordUTF8: Self.password, context: attempt)
            XCTAssertEqual(try BSTXCodec.open(authenticated, expectedKind: .account, passwordUTF8: Self.password, context: attempt),
                           plaintext)
            XCTAssertThrowsError(try BSTXCodec.openPayload(authenticated, expectedKind: .account, passwordUTF8: Self.password,
                                                           context: attempt)) { error in
                let failure = error as? Failure
                XCTAssertEqual(failure?.code, .invalidInput)
                XCTAssertEqual(failure?.scope, attempt.scope)
                XCTAssertFalse(String(describing: error).contains("BSTX-secret-sentinel"))
                XCTAssertFalse(String(reflecting: error).contains("synthetic@example.invalid"))
            }
        }
        let valid = Data(#" { "email" : "synthetic\u0040example.invalid", "\u0076ersion" : 1 } "#.utf8)
        guard case .account(let decoded) = try openTypedFixture(valid, kind: .account, context: attempt) else {
            return XCTFail("Expected account")
        }
        XCTAssertEqual(decoded.email.rawValue, "synthetic@example.invalid")
        expect(.invalidInput) { _ = try openTypedFixture(valid, kind: .identity, context: attempt) }
    }

    func testProviderCandidateRequiresExactOptionalADIShapeAndRemoteEndpoint() throws {
        let badProviders = [
            #"{"providerID":"registry:synthetic","mode":"remote"}"#,
            #"{"providerID":"registry:synthetic","mode":"local","endpointURL":"https://synthetic.example.invalid"}"#,
            #"{"providerID":"registry:synthetic","mode":"remote","endpointURL":"https://name:secret@synthetic.example.invalid"}"#,
            #"{"providerID":"registry:synthetic","mode":"remote","endpointURL":"http://synthetic.example.invalid"}"#,
            #"{"providerID":"registry:synthetic","mode":"unknown"}"#,
            #"{"providerID":"","mode":"local"}"#,
            #"{"providerID":"registry:synthetic","mode":"local","adiBlob":"AQ=="}"#,
            #"{"providerID":"registry:synthetic","mode":"local","adiState":{"identifier":"adi-only"}}"#,
            #"{"providerID":"registry:synthetic","mode":"local","adiState":{"blob":"AQ=="}}"#,
            #"{"providerID":"registry:synthetic","mode":"local","adiState":{"identifier":"test","blob":"AR=="}}"#,
            #"{"providerID":"registry:synthetic","mode":"local","adiState":{"identifier":"test","blob":"AQ"}}"#,
            #"{"providerID":"registry:synthetic","mode":"local","adiState":{"identifier":"","blob":"AQ=="}}"#,
            #"{"providerID":"registry:synthetic","mode":"local","adiState":null}"#,
            #"{"providerID":"registry:synthetic","mode":"local","adiState":{"identifier":"test","blob":""}}"#,
        ]
        for provider in badProviders {
            let input = Data(("{\"version\":1,\"email\":\"synthetic@example.invalid\",\"providerState\":" + provider + "}").utf8)
            expect(.invalidInput) { _ = try openTypedFixture(input, kind: .account, context: context()) }
        }
    }

    func testExportRequiresApplePasswordOptInAndDisallowsKnownPasswordReuse() throws {
        let input = try typedVector("account-identity-adi")
        let attempt = try context()
        let decoded = try BSTXCodec.openPayload(input, expectedKind: .account, passwordUTF8: Self.password, context: attempt)
        guard case .account(let account) = decoded else { return XCTFail("Expected account") }
        let applePassword = try XCTUnwrap(account.applePassword)
        expect(.userRejected) { _ = try BSTXCodec.seal(decoded, passwordUTF8: Self.password, context: attempt) }
        expect(.userRejected) {
            _ = try BSTXCodec.seal(decoded, passwordUTF8: Data(applePassword.utf8), context: attempt,
                                   consentToIncludeApplePassword: true)
        }
        let minimal = BSTXCodec.Payload.account(.init(email: account.email, applePassword: nil, identity: nil, providerState: nil))
        expect(.userRejected) {
            _ = try BSTXCodec.seal(minimal, passwordUTF8: Self.password, context: attempt, knownApplePasswordUTF8: Self.password)
        }
        _ = try BSTXCodec.seal(minimal, passwordUTF8: Self.password, context: attempt)
    }

    func testIncludedIdentityRejectsInvalidPKCS8AlgorithmAndPublicFingerprint() throws {
        let original = try typedVector("identity-rsa")
        let attempt = try context()
        let plaintext = try BSTXCodec.open(original, expectedKind: .identity, passwordUTF8: Self.password, context: attempt)
        // Swift String equality would otherwise allow a Unicode-equivalent spelling of the key.
        let alias = try XCTUnwrap(String(data: plaintext, encoding: .utf8))
            .replacingOccurrences(of: "privateKeyPKCS8", with: "private\u{212A}eyPKCS8")
        expect(.invalidInput) { _ = try openTypedFixture(Data(alias.utf8), kind: .identity, context: attempt) }
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: plaintext) as? [String: Any])
        for (key, value, code) in [
            ("keyAlgorithm", "ec", FailureCode.invalidInput),
            ("privateKeyPKCS8", "AQ==", .invalidInput),
            ("certificateDER", "AQ==", .invalidInput),
            ("publicKeySHA256", Data(repeating: 3, count: 32).base64EncodedString(), .integrityFailure),
            ("publicKeySHA256", Data(repeating: 3, count: 31).base64EncodedString(), .invalidInput)
        ] {
            var broken = fields
            broken[key] = value
            let identityBytes = try JSONSerialization.data(withJSONObject: broken)
            expect(code) { _ = try openTypedFixture(identityBytes, kind: .identity, context: attempt) }
            let accountBytes = try JSONSerialization.data(withJSONObject: [
                "version": 1, "email": "synthetic@example.invalid", "identity": broken
            ])
            expect(code) { _ = try openTypedFixture(accountBytes, kind: .account, context: attempt) }
        }
    }

    func testBackupAndPairingSchemasRejectUnboundOrUnexpectedFields() throws {
        for (name, kind, edits) in [
            ("backup-key", BSTXCodec.Kind.backupKeyMetadata, [
                ("backupID", "ED8C92A1-7C50-4A2D-B3C6-11F23487A9F1"), ("backupID", "00000000-0000-0000-0000-000000000000"),
                ("dataKey", "AQ=="), ("manifestSHA256", "AQ=="), ("headerSHA256", ""), ("zipContents", "AQ==")
            ]),
            ("pairing-lockdown", .pairing, [("protocol", "other"), ("record", "AQ"), ("record", ""), ("deviceID", "private")])
        ] {
            let bytes = try BSTXCodec.open(typedVector(name), expectedKind: kind, passwordUTF8: Self.password, context: context())
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            for (key, value) in edits {
                var broken = fields
                broken[key] = value
                let malformed = try JSONSerialization.data(withJSONObject: broken)
                expect(.invalidInput) { _ = try openTypedFixture(malformed, kind: kind, context: context()) }
            }
        }
    }

    private func assertSyntheticIdentity(_ identity: BSTXCodec.IdentityPayload) throws {
        XCTAssertEqual(Data(SHA256.hash(data: identity.certificateDER)),
                       try ByStoreDomain.SHA256Digest(hex: "1aec9e12ef0e7b73bbd4b4069d314178b4a11cf25ecc99a4bf2ded674429dcb9").bytes)
        XCTAssertEqual(Data(SHA256.hash(data: identity.privateKeyPKCS8)),
                       try ByStoreDomain.SHA256Digest(hex: "09a5487095656778dab7b4df7157e8b8dd3e68126915afc9cc55d3867d3dd305").bytes)
        XCTAssertEqual(identity.publicKey.digest.bytes.base64EncodedString(), "7GmXah3taaIcXWXqchaI79bsZ8lJ+CVf7fK/tHmb+Qs=")
        XCTAssertEqual(String(reflecting: identity), "BSTX identity payload (<redacted>)")
    }

    private func openTypedFixture(_ bytes: Data, kind: BSTXCodec.Kind, context: BSTXCodec.Context) throws -> BSTXCodec.Payload {
        let envelope = try BSTXCodec.seal(bytes, kind: kind, passwordUTF8: Self.password, context: context)
        return try BSTXCodec.openPayload(envelope, expectedKind: kind, passwordUTF8: Self.password, context: context)
    }

    private func typedVector(_ name: String) throws -> Data {
        let fixture = try XCTUnwrap(Self.typedVectors.first { $0.name == name })
        return try XCTUnwrap(Data(base64Encoded: fixture.envelope))
    }
}

extension BSTIDN0003Tests {
    // Independent OpenSSL-sealed fixtures contain only checked-in synthetic RSA material.
    // Expected values are cross-checked by the separate Node.js typed-payload reader.
    private static let typedVectors: [(name: String, kind: BSTXCodec.Kind, envelope: String)] = [
        ("identity-rsa", .identity, """
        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
        bt1hbKIqgqjdN39avp5gGrf4Km+qPFGB3YwTIw==
        """.replacingOccurrences(of: "\n", with: "")),
        ("account-minimal", .account, """
        QlNUWAABAgABhqAREhMUFRYXGBkaGxwdHh8gkZKTlJWWl5iZmpucAAAAAAAAAD4F45dTuALaIpB5FOmRqjERlnPY6Cwn2CKl3/uN
        5QMISO4Ei1No9JNDxp+gz10hxOtCN5kM+Dl1mrqFPTbSVoUHgZ//HO/q/fGcOSTUAj0=
        """.replacingOccurrences(of: "\n", with: "")),
        ("account-remote-no-adi", .account, """
        QlNUWAABAgABhqAhIiMkJSYnKCkqKywtLi8woaKjpKWmp6ipqqusAAAAAAAAAL34b0BCvhB7Uj0mx90o2QYmjJs1jaE8LdWcD7RK
        ym7jG1HDM7NYsWoIaPg4heU1MXtfGMEIfD62uGccrAQcqAmOTMDLf7iXoU+k3/mqkVbas8N3KVzzP97wju2UBir+D+R3qOpZj5fj
        WrDpoif6imF0EKwHP/hERj8IiNJMVpFna754QxZGgajYOKBb/qsqK2lEQRu2GJua/DYKNlK0+/9NvWBudQCDP8qsPZPdRW6SQX3/
        5PtDHPVG5xpbwvUaUGtlU+fyzubJ7+6pSZty
        """.replacingOccurrences(of: "\n", with: "")),
        ("account-local-no-adi", .account, """
        QlNUWAABAgABhqAxMjM0NTY3ODk6Ozw9Pj9AsbKztLW2t7i5uru8AAAAAAAAAH6Q6FyfFFtGsv2hrIJGu7DFt9rESO4xHfB+M4Ib
        kNjPtRS8eX00Tjzr0+yGuCoWv9yhTlWHh2hCDaunYaRpM1VUMF7O1MOAn5jX8v0DcBWFa3iYjMLtnMwUUgAhbTIj1ig1xLUWyc7s
        YHmNf2BhjrvTcgG7IY4/emzjFgzHU61rIXxGIJafLSOf9yTEeN8R
        """.replacingOccurrences(of: "\n", with: "")),
        ("account-identity-adi", .account, """
        QlNUWAABAgABhqBBQkNERUZHSElKS0xNTk9QwcLDxMXGx8jJysvMAAAAAAAAC+oE/K4RLQfRDpl8gEwdiWQwlhJMRljAVJK9DD4E
        DTFRaJ8J/MBg8AmNS9W2KLoNcAvDMb3DGZuk7+fcrSOcPduS3bOQ2zwSHd+fU5/6yOy7Wl4w4tzJ07R3EB1tAU1CkIZCUW92fShj
        K99o0vrfC6XRMemOGB64jWiwGI8rS8wkkv+agqTvgET+ATKAh8dvytM0X0e7MAp+Rj13Q/5/jDWafWJQY1xL68Kg2LAoBnKDX5dW
        pOfZJG/+W+Tt9yq1JmmGlVNj9QqlC2BN9hiijsCair00EnJ5cdp6+mJTrH3FDMDYMqeAn8np3VDK0VD4KGocO3+boA1yqdi26l1e
        W9vwGLRFpCUQFuarOAqhdX2HVq70YykPwwjRBkRwZxW/LFimOJWYYgL5ciUkO9+dDyUnp3AGzJyUO69K/ONX679zsnLLIqN+V0oj
        6XCj1w/6MIQAq17mtxB01bq1Ss56QjwTqJcnwkyPRkDNQoCfDWPPi9VFX4hMvB2VigAx+RCSUiep8ohp8umCP8B33GtNfR8c1Wew
        PbATfgUcLJOk9yMjriqpKqxdPbGqtf17NxIXzfOBfLUSs3uSGTV26GzYxocU707efgmhfUzMuJwUYjP3XWcAzGLxfy7sYIzZ1GIp
        5W98wY24ChytibXQK7uaCAfkOPw/g+Eqf832kfbGd7fsatZlIvm0WSfOOcwGRXjPNJBXG6g4pkBpY/ORmnnoI5whog9+jdSq3rzc
        3CNVRAlFMchFJBhXkn2hs0hcQm7eRliWZ7Scie1AW1bqJixHySkJXUBlvt2I3w0fdRK8xbOUTfeKl/k9SqiBG+3F4N8WLKR8MYZF
        xQv11LfNVD96o1uKVlvJZZ9bnhCKAbQjaGBCGZ7ivL93jRLzFNsnE7bmKdfWSU9m8zq1MwotiqwMffr8qi5J+AygOz82Ftkp0I0M
        ozaMEXAusD4UzE23QZFL5ysOlkbAfMpL/l5IlyVemPD9Zjp86bbQ6Sdkwmmxdt2fAiMNrLATeDdNfBA1yWCksxq+YBat3Dav8JoB
        qUQ4RYFubbhsuy9B1JPaqPwOtAX/ckTvhOt+80GZcQ7P0+cL0IECztNVdK18o5dJW9iqsGg2tZ5OsBMdfUkvvijmyTODDMyxjLC/
        cHMX4P3aA8hKC3q/AFT1+ZO+GwmTeY6v8Itm5bTCgE6Qu2B+9/2Ft6mdykY/zWBUQqSvwxXJsOFDFE7v9PclNOeCYW4CAqu0KcJ0
        sA1WwLVmTVSVnVN60yqMBegcd1J6NXVJ/Jo+nISP5ZWk5Y8FbDfG34gUnJwVROGQ5IjiXkW2/rspSF/RZ0+m0C0yqgrVWB/kAbvn
        F5+rRoeaBl3Re4fePF9EgO8pXvXIoMcKdpwnCW/SivGLZkc6Ebw64pWrpypcFmN9QzpV74zBou24PuDr8JGgrQiYqo+Nw4EJpg4x
        6i3RXLTjABolLwlic/lRXMckCKrFE6nl0dIwmtgfpKa7h2RVapQCXNKvdhrPN6/zxLAvv1ePMrFFhYrwF7ZWmoykrRkLUggwBgqO
        U5Vi9vli3syBVWq4UnH7jdPqWxVgRlswmj1rDrD/anW8kql2iNdyBfVNv/qykokhQkaATywOByzmoq0tLgPRWoVRjecWq1oea2uH
        Yq9hc9BcDyhgAsZ3GHhOAcDaJe7BU620lJUtvEs6AHMQxk7SY+V945woTJ4Pbqh2P8I4yD4N+TWDRgoqvAyWuM7T5jGYUz4Bhv+4
        7ryn0sUYeinjp/v0iqRsopbwJgbVVO4P2SAcmETDllLzo5JrnhzVYOiySx5D0fAZwN4mcCy48JEZ/cGhkGAOP21AWZ/OS6l8RVj8
        C7x3PHUGNQHF2rg9vmKiGE8JZMdRmX7ddfmp43RTYchFiAOeWHj7+i/pJp4r6ZchGU69QnhAUfANGwUEUiUrsfDZJifT4v1lS1gP
        rvoK1nX5cIAJoXWgssuBPCe+zsLbn6UGpz72Az20uFEwc6SUjetHuPS/20CUSMDyov5K1nNKLFWCP+wzrOuWotxsnL4Wo62/EKRY
        zgcBPBziYjmy/PFj2bK5BKVbiHU1kfkKEUCozIq00daQo1WO5kHmsOu/8+nPFJhj/u8vjmEnmx5d3Z/CBiwjhdKpie4sptGvg4BA
        PK2NBHXEb61dd6fb9dX5kiYxC20WWJGgL/dw78ES5meypKICHfRWF1AKJP/rsdEwp/fHodk6/bSCBqOHarcG+DV+AmlUH7SrjPTb
        +OlquA7WXWGfWr3Ctz9tPmWwVxO5NP+vGTocCMe3X2y1aq4CjCKCKpACeqJyf247tEpDkB4/FWreVepjj0s7bJMPJLOyd85YZXr5
        3o51/FwXvghR/TmoK4QLHoatG9j4/iU+RPIjE5WITOHTO+1el4IYmXVgWOSYTitFQJ8v1hJktbvdt43ARvb912/6Oj5nhNxwuaZT
        V2NNiFqgm18SD2gpsIenD0grA+2FK3T1KCyRkGrG038BbjoNHd07n4pq8Gu1Z9N2Mi3ZxRe549beeNVQvasVfqE02lqWjVKACGmT
        cL1qcP/lWO6UR3NekXxMdN8XExtmqz+k7l+1807PmHRnGEdMT9LpyTW+/HD/Oq4q7cQrzQ3ipee0Dqs9xcWoDi6Qr8Ts9yQnSkF3
        h0F24qT2Zta2gWYQKW/HDkbIK1SzymoWewVVg8ezvpngi95lv45AiFlsRSj1y5f6KYvDHcvrErm6lkpdYyxWYZlgOn0EqtHd3KU3
        OUlCE8E8qtc7slU1pRB1oOfAAz5Pc1eJWfRh6U7uhnI0ESGqpt+7t0Ips4FGnFuw896LBhd6qNYlFRWBPuDZ8afcTIM+pxuoiJBx
        ML662mQGPUMyLukwnLHXSjSEQFMXW4EjrDxzVak8v8vWOv8dh73hP+4amicy7BdfdUZxkrB1HKD2JiLAfCJkOPD1W3SBUDzdZgeA
        8au7I6oFVlTwZOmjLljNaeC0uMm0FiKJQ5jAuqvkeEA1HG8chVBwfivM3/gp66slSTrRe5m/N0fCppWGZJdHUGxGeJa5Ol/t0y94
        MzgL8JYZmGcZwPza6NGbnv6vSxkn1Wed7eab4uOM4ZSIZGWR/bRGW5apVh7WvfN80L/OXQKOTgRVcFmWlNgkRqgrcbDiWKJ54ilX
        HiIV0d6j7pDCuGUQ95am+iAQS+kmoFJx//fmp8XQI9VvRI1fnTPYkfX+I75OhjmDr1J7AtntOM9SoC0RrcQrL0afdx2omYKQcIfW
        Eyi/QJXyDU+dRmXG2E7XovSMCDEMFMsMdQmW97TCX/ISW8bUQxAGFiyUxPdhNYS3fHfqxVW5bLGR/WTuUBvs5QVX6zANM/b6zPkz
        h8OpgKaEjEvbHtv6wrf+ob7SMbQwIx55h7ZvIqYvY7/74w9EYDhbf3N8f8VvpbAkxBGv6pxYlw9U/gW8iNnZicefFedIGBDP/GSo
        gSju3/tB7tqP9Fkz6EFaSw0pcM9hD+K8zJP4xymw0qk8rGQzwJoFQ7ls4usS+c0f6ww1gfgkhwEu0U5TyKJzahnIdNs7oupDVj7v
        MTeO6q+4rFRn+KRxlCuPoThZP5dF0pgEt/ntY8y4ldwlNbQupY+uqt7VZjrx3auuDFo3THFU5Ye0dcPeEr3H1D3o2S+4owN29+lC
        fqk8Ut57g1Uw4C13AV5Yz1wc+qaOKLaZw2zFl7VHlvcRtuetPspRzbGvfGLL1XFcnUKd5OhVc5EjWFKuKSW5WCFZdx34siBJPdOo
        Y/jzljnnBUVEGPo+RO4zpIaN/kso8+EY6YXU8Rq3Q6qD+cRaPA/SAYLj/aa/SBlkDrgJsZyvAcCSWew4GM1tcuOzXQV/cOCpQ/6E
        AhtT8rXiOTCSLKHUGf4n4cHA/JXmyAurIetdIw95SviJFj5ZxkAQoZYS2yLLmy787gKzVV5jGeOdjn4vzFL901Dn5o3dk03QZB1u
        sPfqhmNO/3IIMt3fVZcklpqE90wI58bB+SKV+kQwMDg3dhesS9QNNH/yS4FzV+WONmi29jyyotB3dhlndZpWToY19Spzhz1rwg74
        aW1ZTakzH9UQSXaj5WIlGnGVVgfzt4cgMBaccA0DPqeCDxoiTcQ=
        """.replacingOccurrences(of: "\n", with: "")),
        ("backup-key", .backupKeyMetadata, """
        QlNUWAABAwABhqBRUlNUVVZXWFlaW1xdXl9g0dLT1NXW19jZ2tvcAAAAAAAAAQfaHDf9qH+yWILDor2xIws7unMrgpZu8d2PPlsG
        b1etOt4G1bZcj4QGbBvaAJGFvTcyHf9ZhAzN1++38lDKGLE8wteniwqlhkITuLRp/jyDJjWDTNT+d62fZIGv7BxCzVekHftr2M0l
        19cixSl5iUCnJja/ecN5EiZbYsZIHDaJsx/RHhqNeBUzD9PCLztNTz4aobOVUcrHv4GnTT7HTUfsZkVdyT7c0mP5xItTaZ9jlpGx
        3g9twM/XmYgENgKgowE/sci7BQCgVAVSQYPb3y8XT4SrV9VtdJQW8GN0Op9VE82fIxaBMjtdRDBG6t9Kmff1K2Ein3zkBTfcnTHw
        1IyQsRMAfOBzn8v6FwPzVTIQf4bgooUqqU0=
        """.replacingOccurrences(of: "\n", with: "")),
        ("pairing-lockdown", .pairing, """
        QlNUWAABBAABhqBhYmNkZWZnaGlqa2xtbm9w4eLj5OXm5+jp6uvsAAAAAAAAALBwIy+xCaznShuvPnX13HHGXHwwngoIHyStLsb4
        35yCACjyy4lzBiaLkSKz6Pk+T+rsPxTYZO2KMYic7aCq4V/xzzJeCeqefSozycheAMtp16a9noRvy2I8kkXKhSoct8BqNRFxmVTi
        SwMK5QIuHkA1XyBuxVU33i6wmTEKJmOIeV2hfCWkegEA6UzdyjtduDLzkrSRNMBZuZzg3ZtwU9j+g2UuJPH2QGFa4dLsqdzPIZ0E
        bu1aO4gjA9wkiKZz0t0=
        """.replacingOccurrences(of: "\n", with: "")),
        ("pairing-remotePairing", .pairing, """
        QlNUWAABBAABhqBxcnN0dXZ3eHl6e3x9fn+A8fLz9PX29/j5+vv8AAAAAAAAALWQuaGIcRs8JmCfQjPkK262ywwLt/WhI318pWMU
        fdphLmmlgioAdPbhShzGiuzpkp5Cyh6qhm+jTAVGCAdg7a6IwikikTiFedzAI4fjgwUNIB7DHP66FfkJNdJV4bWAz2EcKLt76VPA
        b+Eyp8yOTMGk9aRC0VrMENch3gBJsl2NEWTSupP1/jMksB99GbX/5jVvM9a4zV/RXwwh6/DXHJKVOqmlWAyfCBaZPnngEUYfTxux
        0f0rM4TES6PG0EPJ+MtOcA9e1w==
        """.replacingOccurrences(of: "\n", with: "")),
    ]
}

extension BSTIDN0003Tests {
    func testProtectedIdentityStagesOnlyAnEnvelopeUnderTheExactExpiringM06Scope() async throws {
        let clock = BSTXStagingClock()
        let attempt = try stagingContext(clock)
        let root = stagingFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = ProtectedFileStore(rootURL: root, installationID: attempt.scope.installationID, clock: clock)
        let generations = ContextGenerations(account: .init(rawValue: 3), team: .init(rawValue: 5))
        let fileAuthority = try FileScope(rootID: UUID(), owner: .identities, operation: attempt.operation,
            scope: attempt.scope, generations: generations, allowedActions: [.write, .read, .delete],
            deadline: .init(instant: .init(uptimeNanoseconds: 15)))
        let identity = try stagingIdentity(attempt)
        let outputID = UUID()

        expect(.staleGeneration) {
            _ = try BSTXCodec.prepareIdentityExport(identity, outputID: outputID, passwordUTF8: Self.password,
                generations: .init(account: .init(rawValue: 2), team: .init(rawValue: 5)),
                authorization: fileAuthority, context: attempt)
        }
        let wrongOwner = try FileScope(rootID: fileAuthority.rootID, owner: .accountTransfer, operation: attempt.operation,
            scope: attempt.scope, generations: generations, allowedActions: [.write], deadline: fileAuthority.deadline)
        expect(.invalidInput) {
            _ = try BSTXCodec.prepareIdentityExport(identity, outputID: outputID, passwordUTF8: Self.password,
                generations: generations, authorization: wrongOwner, context: attempt)
        }

        let output = try BSTXCodec.prepareIdentityExport(identity, outputID: outputID, passwordUTF8: Self.password,
            generations: generations, authorization: fileAuthority, context: attempt)
        let staged = try await BSTXCodec.stageIdentity(output, authorization: fileAuthority, files: files, context: attempt)
        guard case .staged(let file) = staged.outcome else { return XCTFail("Expected an encrypted candidate") }
        XCTAssertEqual(file, output.file)
        XCTAssertEqual(file.id, outputID)
        XCTAssertEqual(file.owner, .identities)
        XCTAssertEqual(file.scope, attempt.scope)
        XCTAssertEqual(file.generations, generations)
        let read = try await files.files(.read(file, leaseDeadline: fileAuthority.deadline), authorization: fileAuthority)
        guard case .readLease(let lease) = read.outcome else { return XCTFail("Expected an expiring read lease") }
        XCTAssertEqual(lease.deadline, fileAuthority.deadline)
        let password = Self.password
        try await files.withBorrowedFile(lease, authorization: fileAuthority) { @Sendable raw in
            let bytes = Data(raw)
            XCTAssertTrue(bytes.starts(with: Data("BSTX".utf8)))
            XCTAssertNil(bytes.range(of: identity.privateKeyPKCS8))
            guard case .identity(let opened) = try BSTXCodec.openPayload(bytes, expectedKind: .identity,
                       passwordUTF8: password, context: attempt) else { return XCTFail("Expected identity") }
            XCTAssertEqual(opened.publicKey, identity.publicKey)
        }

        let finalRead = try await files.files(.read(file, leaseDeadline: fileAuthority.deadline), authorization: fileAuthority)
        guard case .readLease(let expiredLease) = finalRead.outcome else { return XCTFail("Expected second read lease") }
        clock.set(15)
        do {
            try await files.withBorrowedFile(expiredLease, authorization: fileAuthority) { @Sendable _ in
                XCTFail("Expired output was exposed")
            }
            XCTFail("Expected expiration")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        let cleanupAuthority = try FileScope(rootID: file.rootID, owner: .identities, operation: attempt.operation,
            scope: attempt.scope, generations: generations, allowedActions: [.delete], deadline: attempt.deadline)
        let cleaned = try await files.files(.cleanupStage(file, expectedRevision: file.revision), authorization: cleanupAuthority)
        XCTAssertEqual(cleaned.outcome, .cleaned(file))
    }

    func testIdentityStorageFailureAndUncertainStageAreNeverReportedAsSuccess() async throws {
        let clock = BSTXStagingClock()
        let attempt = try stagingContext(clock)
        let identity = try stagingIdentity(attempt)
        let generations = ContextGenerations(account: .init(rawValue: 3), team: .init(rawValue: 5))
        for interruptedAcknowledgment in [false, true] {
            let root = stagingFixtureRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let files = ProtectedFileStore(rootURL: root, installationID: attempt.scope.installationID, clock: clock,
                fault: { point in
                    if interruptedAcknowledgment, point == .rename { clock.set(attempt.deadline.instant.uptimeNanoseconds) }
                    return !interruptedAcknowledgment && point == .fileSync ? EIO : nil
                })
            let authority = try FileScope(rootID: UUID(), owner: .identities, operation: attempt.operation,
                scope: attempt.scope, generations: generations, allowedActions: [.write, .read, .delete],
                deadline: attempt.deadline)
            let prepared = try BSTXCodec.prepareIdentityExport(identity, outputID: UUID(), passwordUTF8: Self.password,
                generations: generations, authorization: authority, context: attempt)
            do {
                let receipt = try await BSTXCodec.stageIdentity(prepared, authorization: authority, files: files, context: attempt)
                guard interruptedAcknowledgment, case .unknown(let failure) = receipt.outcome else {
                    return XCTFail("Expected filesystem failure or an uncertain stage")
                }
                XCTAssertEqual(failure.code, .unknownOutcome)
                XCTAssertEqual(failure.operationID, attempt.operation.operationID)
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, interruptedAcknowledgment ? .unknownOutcome : .backendFailure)
                XCTAssertEqual(failure.scope, attempt.scope)
                XCTAssertFalse(String(reflecting: failure).contains("private-bstx-team"))
            }
            if interruptedAcknowledgment {
                let recovery = try FileScope(rootID: authority.rootID, owner: .identities, operation: attempt.operation,
                    scope: attempt.scope, generations: generations, allowedActions: [.delete],
                    deadline: .init(instant: .init(uptimeNanoseconds: 30)))
                let receipt = try await files.files(.cleanupStage(prepared.file, expectedRevision: prepared.file.revision),
                                                   authorization: recovery)
                XCTAssertEqual(receipt.outcome, .cleaned(prepared.file))
            }
        }
    }

    private func stagingContext(_ clock: BSTXStagingClock) throws -> BSTXCodec.Context {
        let base = try context(clock)
        let scope = try Scope(installationID: base.scope.installationID, accountID: AccountID(UUID()),
                              teamID: AppleTeamID("private-bstx-team"))
        return BSTXCodec.Context(operation: base.operation, scope: scope, deadline: base.deadline, clock: clock)
    }

    private func stagingIdentity(_ attempt: BSTXCodec.Context) throws -> BSTXCodec.IdentityPayload {
        let input = try typedVector("identity-rsa")
        guard case .identity(let result) = try BSTXCodec.openPayload(input, expectedKind: .identity,
            passwordUTF8: Self.password, context: attempt) else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }

    private func stagingFixtureRoot() -> URL {
        let parent = ProcessInfo.processInfo.environment["BYSTORE_BSTX_TEST_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let path = parent.standardizedFileURL.resolvingSymlinksInPath().path
        // Foundation can report the system's /var alias even after resolving the URL.
        // The protected store deliberately opens every component without following symlinks.
        let physicalPath = path.hasPrefix("/var/") ? "/private" + path : path
        return URL(fileURLWithPath: physicalPath, isDirectory: true)
            .appendingPathComponent("bstx-stage-\(UUID().uuidString)", isDirectory: true)
    }
}

private final class BSTXStagingClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant: UInt64 = 10

    func set(_ value: UInt64) { lock.withLock { instant = value } }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: instant) } }
}
