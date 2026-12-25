import ByStoreDomain
@testable import ByStoreInfrastructure
import ByStoreWorkflows
import CryptoKit
import Foundation
import Security
import XCTest

@MainActor
final class BSTDEV0011Tests: XCTestCase {
    func testRemotePairingAcceptsBothReferenceEncodingsAndStaysUnverifiedAfterReopen() async throws {
        let fixture = try PairingImportFixture()
        let stack = try await fixture.open()
        let data = try fixture.xml(fixture.remoteFields())
        let input = try fixture.input(data)
        let record = try await stack.workflow.run(input, expectedDevice: fixture.device)
        XCTAssertEqual(record.peer, fixture.remotePeer)
        XCTAssertEqual(record.identity.contentDigest, input.claimedDigest)
        XCTAssertEqual(record.revision, 1)
        XCTAssertEqual(record.status, .unverified)
        XCTAssertEqual(fixture.keychain.secrets, [data])
        let unselected = try await stack.repository.restoredSelection()
        XCTAssertNil(unselected)

        try await stack.store.close()
        let reopened = try await fixture.open()
        let snapshot = try await reopened.repository.read(scope: input.context.scope, generations: input.context.generations)
        XCTAssertEqual(snapshot.rows.compactMap(\.pairing), [record])
        XCTAssertNil(snapshot.device)

        let textData = try fixture.xml(fixture.remoteFields(base64: true))
        let replacement = try fixture.input(textData)
        let stored = try await reopened.workflow.run(replacement, expectedDevice: fixture.device)
        XCTAssertEqual(stored.revision, 2)
        XCTAssertEqual(stored.credential.scope, record.credential.scope)
        XCTAssertNotEqual(stored.identity, record.identity)
        XCTAssertEqual(Set(fixture.keychain.secrets), [data, textData])
        let liveVerifications = await fixture.owner.verifications
        XCTAssertEqual(liveVerifications, 0)
    }

    func testLockdownChecksExactDeviceAndCertificateCorrespondence() async throws {
        let fixture = try PairingImportFixture()
        let fields = try fixture.lockdownFields()
        let data = try fixture.xml(fields)
        let lockdown = try PairingFileFormat(bytes: data)
        let peer = try lockdown.lockdownPeerClaim(for: fixture.device)
        let stack = try await fixture.open()
        await fixture.target.set(peer: peer)
        let good = try fixture.input(data, kind: .lockdown)
        let record = try await stack.workflow.run(good, expectedDevice: fixture.device)
        XCTAssertEqual(record.peer, peer)
        XCTAssertEqual(record.status, .unverified)

        var wrong = fields
        wrong["UDID"] = "private-other-device-0011"
        let bad = try fixture.input(fixture.xml(wrong), kind: .lockdown)
        await expect(.conflictingIdentity) { try await stack.workflow.run(bad, expectedDevice: fixture.device) }

        wrong = fields
        wrong["HostCertificate"] = try fixture.rsaFixture("../BSTIDN0009/wrong-issuer.der")
        let mismatch = try fixture.input(fixture.xml(wrong), kind: .lockdown)
        await expect(.integrityFailure) { try await stack.workflow.run(mismatch, expectedDevice: fixture.device) }
        XCTAssertEqual(fixture.keychain.secrets, [data])
    }

    func testExplicitChoiceResolvesBothProtocolsAndMismatchRemainsVisible() throws {
        let fixture = try PairingImportFixture()
        let remote = try fixture.remoteFields()
        let lockdown = try fixture.lockdownFields()
        let both = try PairingFileFormat(bytes: fixture.xml(remote.merging(lockdown) { first, _ in first }))
        XCTAssertEqual(both.inspection.protocols, [.lockdown, .remotePairing])
        XCTAssertEqual(try both.inspection.resolve(preferred: .lockdown), .lockdown)
        XCTAssertEqual(try both.inspection.resolve(preferred: .remotePairing), .remotePairing)
        XCTAssertThrowsError(try both.inspection.resolve(preferred: nil)) { error in
            XCTAssertEqual((error as? Failure)?.code, .conflictingIdentity)
        }
        let one = try PairingFileFormat(bytes: fixture.xml(remote))
        XCTAssertEqual(try one.inspection.resolve(preferred: nil), .remotePairing)
        XCTAssertEqual(try one.inspection.resolve(preferred: .lockdown), .remotePairing)
    }

    func testTextCompatibilityAndExactByteBudget() throws {
        let fixture = try PairingImportFixture()
        var fields = try fixture.remoteFields()
        fields["note"] = "Valid legacy café"
        let utf8 = try fixture.xml(fields)
        let text = try XCTUnwrap(String(data: utf8, encoding: .utf8))
        let latin1 = try XCTUnwrap(text.data(using: .isoLatin1))
        let utf8Result = try PairingFileFormat(bytes: utf8)
        let latinResult = try PairingFileFormat(bytes: latin1)
        XCTAssertEqual(latinResult.inspection.protocols, utf8Result.inspection.protocols)
        XCTAssertNotEqual(latinResult.inspection.digest, utf8Result.inspection.digest)
        try latinResult.validate(for: fixture.remotePeer)
        let bom = Data([0xef, 0xbb, 0xbf]) + utf8
        XCTAssertEqual(try PairingFileFormat(bytes: bom).inspection.protocols, [.remotePairing])

        let limit = ScopedVault.maximumSecretBytes
        let exact = utf8 + Data(repeating: 0x20, count: limit - utf8.count)
        XCTAssertEqual(try PairingFileFormat(bytes: exact).inspection.protocols, [.remotePairing])
        XCTAssertThrowsError(try PairingFileFormat(bytes: exact + Data([0x20]))) { error in
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
        }
    }

    func testMalformedAndExcessiveXMLAndBinaryRejectBeforeStorage() throws {
        let fixture = try PairingImportFixture()
        let data = try fixture.xml(fixture.remoteFields())
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        let fixtures = [
            Data(data.dropLast(12)),
            try PropertyListSerialization.data(fromPropertyList: fixture.remoteFields(), format: .binary, options: 0),
            Data(text.replacingOccurrences(of: "<key>identifier</key>",
                with: "<key>identifier</key><string>private-duplicate</string><key>identifier</key>").utf8),
            Data(("<plist><dict><key>private-entity</key>" + String(repeating: "<array>", count: 25)
                  + String(repeating: "</array>", count: 25) + "</dict></plist>").utf8),
            Data("<!DOCTYPE plist [<!ENTITY x 'private-expanded'>]><plist><dict><key>k</key><string>&x;</string></dict></plist>".utf8),
            Data(repeating: 0x20, count: ScopedVault.maximumSecretBytes + 1),
        ]
        for malformed in fixtures {
            XCTAssertThrowsError(try PairingFileFormat(bytes: malformed)) { error in
                XCTAssertEqual((error as? Failure)?.code, .invalidInput)
                XCTAssertFalse(String(reflecting: error).contains("private-"))
            }
        }
        XCTAssertTrue(fixture.keychain.secrets.isEmpty)
    }

    func testMalformedAndMismatchedKeysAndPrivateDiagnostics() async throws {
        let fixture = try PairingImportFixture()
        let stack = try await fixture.open()
        var fields = try fixture.remoteFields()
        fields["public_key"] = 17
        let integerKey = try fixture.input(fixture.xml(fields))
        fixture.source.failCleanup(for: integerKey.input.id)
        await expect(.invalidInput) { try await stack.workflow.run(integerKey, expectedDevice: fixture.device) }

        fields["public_key"] = Data(repeating: 0, count: 32)
        let mismatch = try fixture.input(fixture.xml(fields))
        await expect(.integrityFailure) { try await stack.workflow.run(mismatch, expectedDevice: fixture.device) }

        fields["identifier"] = String(repeating: "m", count: 65)
        let oversized = try fixture.input(fixture.xml(fields))
        await expect(.invalidInput) { try await stack.workflow.run(oversized, expectedDevice: fixture.device) }
        XCTAssertTrue(fixture.keychain.secrets.isEmpty)

        let bytes = try fixture.xml(fixture.remoteFields())
        let valid = try fixture.input(bytes)
        let record = try await stack.workflow.run(valid, expectedDevice: fixture.device)
        for representation in [String(describing: record), String(reflecting: record)] {
            XCTAssertFalse(representation.contains(fixture.remotePeer.liveIdentifier.rawValue))
            XCTAssertFalse(representation.contains(record.credential.id.uuidString))
            XCTAssertFalse(representation.contains(record.identity.contentDigest.digest.hex))
        }
    }

    func testExactDigestScopeVersionAndRecordedAuthorityPrecedeMutation() async throws {
        let fixture = try PairingImportFixture()
        let stack = try await fixture.open()
        let data = try fixture.xml(fixture.remoteFields())
        let input = try fixture.input(data)
        await expect(.staleGeneration) { try await stack.workflow.run(input, expectedDevice: DeviceID(rawValue: UUID())) }
        let wrongVersion = try fixture.input(data, version: 2)
        await expect(.invalidInput) { try await stack.workflow.run(wrongVersion, expectedDevice: fixture.device) }
        await fixture.target.set(generations: ContextGenerations(device: DeviceGeneration(rawValue: 9),
                                                                 pairing: PairingGeneration(rawValue: 1)))
        await expect(.staleGeneration) { try await stack.workflow.run(input, expectedDevice: fixture.device) }
        await fixture.target.set(generations: fixture.generations)
        let changed = try fixture.input(data + Data([0x20]), claimedBytes: data)
        await expect(.integrityFailure) { try await stack.workflow.run(changed, expectedDevice: fixture.device) }
        XCTAssertTrue(fixture.keychain.secrets.isEmpty)
        XCTAssertEqual(fixture.source.consumed, [changed.input.id])
    }

    func testTargetChangesAfterVaultHandoffRetainOriginalActiveRecord() async throws {
        let fixture = try PairingImportFixture()
        let stack = try await fixture.open()
        let data = try fixture.xml(fixture.remoteFields())
        let first = try fixture.input(data)
        let candidate = try await stack.workflow.run(first, expectedDevice: fixture.device)
        let snapshot = try await stack.repository.read(scope: fixture.scope, generations: fixture.generations)
        let selection = try await stack.repository.commit(.select(candidate), context: fixture.context(),
            expected: snapshot.writeRevision, expectedSelectionRevision: 0)
        let previous = selection.intent.proposed
        await fixture.target.set(revision: previous.ownerRevision)
        let newer = try fixture.input(fixture.xml(fixture.remoteFields(base64: true)))
        fixture.keychain.afterAdd = { fixture.clock.move(to: 100) }
        await expect(.deadlineExceeded) { try await stack.workflow.run(newer, expectedDevice: fixture.device) }
        fixture.clock.move(to: 1)
        let final = try await stack.repository.read(scope: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(final.rows.compactMap(\.pairing).map(\.status), [.authenticated])
        XCTAssertEqual(final.rows.compactMap(\.pairing).first?.identity, candidate.identity)
        let restored = try await stack.repository.restoredSelection()
        XCTAssertEqual(restored, previous)
        XCTAssertEqual(fixture.keychain.secrets.count, 2)
        XCTAssertEqual(fixture.keychain.deletions, 0)
    }

    func testCancellationBeforeReadAndAcrossOwnerSuspension() async throws {
        let fixture = try PairingImportFixture()
        let stack = try await fixture.open()
        let data = try fixture.xml(fixture.remoteFields())
        let first = try fixture.input(data)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await stack.workflow.run(first, expectedDevice: fixture.device)
        }
        await expect(.cancelled) { try await cancelled.value }
        let initialReads = await fixture.target.reads
        XCTAssertEqual(initialReads, 0)

        await fixture.target.pause()
        let second = try fixture.input(data)
        let task = Task { try await stack.workflow.run(second, expectedDevice: fixture.device) }
        await fixture.target.waitUntilRead()
        task.cancel()
        await fixture.target.resume()
        await expect(.cancelled) { try await task.value }
        XCTAssertEqual(fixture.source.consumed, [])
        XCTAssertTrue(fixture.keychain.secrets.isEmpty)
    }

    func testOwnerUnknownAfterSaveReconcilesOriginalWitnessWithoutReplay() async throws {
        let fixture = try PairingImportFixture()
        let stack = try await fixture.open()
        let data = try fixture.xml(fixture.remoteFields())
        let input = try fixture.input(data)
        await stack.store.armDevicePublicationFaultForTesting(.unknownAfterSave)
        await expect(.unknownOutcome) { try await stack.workflow.run(input, expectedDevice: fixture.device) }
        try await stack.store.close()
        let reopened = try await fixture.open()
        let receipt = try await reopened.repository.reconcile(input.context.operation)
        XCTAssertNotNil(receipt.ownerCommit)
        XCTAssertEqual(receipt.intent.operation, input.context.operation)
        let rows = try await reopened.repository.read(scope: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(rows.rows.compactMap(\.pairing).map(\.identity.contentDigest), [input.claimedDigest])
        await expect(.duplicateIdentity) { try await reopened.workflow.run(input, expectedDevice: fixture.device) }
        XCTAssertEqual(fixture.keychain.secrets, [data])
        XCTAssertEqual(fixture.keychain.additions, 1)
    }

    func testDefinitiveVaultFailureAndUncertainVaultHandoff() async throws {
        let fixture = try PairingImportFixture()
        let stack = try await fixture.open()
        let data = try fixture.xml(fixture.remoteFields())
        fixture.keychain.failNext = true
        let rejected = try fixture.input(data)
        await expect(.unavailable) { try await stack.workflow.run(rejected, expectedDevice: fixture.device) }
        XCTAssertTrue(fixture.keychain.secrets.isEmpty)

        fixture.keychain.uncertainNext = true
        let uncertain = try fixture.input(data)
        await expect(.unknownOutcome) { try await stack.workflow.run(uncertain, expectedDevice: fixture.device) }
        let snapshot = try await stack.repository.read(scope: fixture.scope, generations: fixture.generations)
        XCTAssertTrue(snapshot.rows.isEmpty)
        XCTAssertEqual(fixture.keychain.secrets, [data])
        XCTAssertEqual(fixture.keychain.deletions, 0)
    }

    func testOnlyOriginalInputGateCanPublishOwnerRow() async throws {
        let fixture = try PairingImportFixture()
        let stack = try await fixture.open(usesRawInputAdapter: true)
        let data = Data("private-wrong-adapter-fixture".utf8)
        let input = try fixture.input(data)
        let identity = PairingRecordIdentity(recordID: .init(rawValue: input.context.operation.attemptID.rawValue),
                                             contentDigest: input.claimedDigest)
        fixture.source.namespace(.pairing(identity: identity, protocolKind: .remotePairing), for: input.input)
        await expect(.unknownOutcome) { try await stack.workflow.run(input, expectedDevice: fixture.device) }
        let snapshot = try await stack.repository.read(scope: fixture.scope, generations: fixture.generations)
        XCTAssertTrue(snapshot.rows.isEmpty)
        XCTAssertEqual(fixture.keychain.deletions, 0)
    }

    func testWrongOwnerReceiptIsReconciliationRequired() async throws {
        let fixture = try PairingImportFixture()
        let input = try fixture.input(fixture.xml(fixture.remoteFields()))
        let scope = try Scope(installationID: fixture.scope.installationID, deviceID: DeviceID(rawValue: UUID()))
        let device = try XCTUnwrap(scope.deviceID)
        let peer = PairingPeerBinding(deviceID: device, protocolKind: .remotePairing,
            liveIdentifier: fixture.remotePeer.liveIdentifier, publicKeyFingerprint: fixture.remotePeer.publicKeyFingerprint)
        let wrong = try PairingRecordRef(identity: .init(recordID: .init(rawValue: UUID()), contentDigest: input.claimedDigest),
            peer: peer, revision: 1, formatVersion: input.formatVersion,
            credential: SecretRef(id: UUID(), owner: .pairing, purpose: .pairingCredential, scope: scope,
                                  generations: fixture.generations, protectionClass: .pairingCredential),
            scope: scope, generations: fixture.generations, status: .unverified)
        let workflow = PairingFileImport(clock: fixture.clock) { _, _ in wrong }
        await expect(.unknownOutcome) { try await workflow.run(input, expectedDevice: fixture.device) }
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> PairingRecordRef,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await work()
            XCTFail("Expected typed pairing failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            if code == .unknownOutcome {
                XCTAssertEqual(failure.recoveryAction, .reconcileEffect, file: file, line: line)
            }
            for output in [String(describing: failure), String(reflecting: failure)] {
                XCTAssertFalse(output.contains("private-"), file: file, line: line)
            }
        } catch {
            XCTFail("Expected redacted Failure", file: file, line: line)
        }
    }
}

private struct PairingImportFixture {
    struct Stack {
        let store: PrivateStore
        let repository: DeviceConnectivityRepository
        let workflow: PairingFileImport
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("BSTDEV0011-\(UUID())", isDirectory: true)
    let schemaID = StoreSchemaID(rawValue: UUID())
    let authorityID = UUID()
    let device = DeviceID(rawValue: UUID())
    let scope: Scope
    let generations = ContextGenerations(device: DeviceGeneration(rawValue: 1), pairing: PairingGeneration(rawValue: 1))
    let source = PairingFixtureInput()
    let clock = PairingFixtureClock()
    let keychain = PairingFixtureKeychain()
    let owner = PairingFixtureOwner()
    let target: PairingFixtureTarget
    let remotePeer: PairingPeerBinding

    init() throws {
        scope = try Scope(installationID: InstallationID(rawValue: UUID()), deviceID: device)
        remotePeer = try PairingPeerBinding(deviceID: device, protocolKind: .remotePairing,
            liveIdentifier: DevicePeerIdentifier("private-target-0011"),
            publicKeyFingerprint: PublicKeyFingerprint(digest: SHA256Digest(bytes: Data(repeating: 0x61, count: 32))))
        target = PairingFixtureTarget(.init(scope: scope, generations: generations, peer: remotePeer, selectionRevision: 0))
    }

    func open(usesRawInputAdapter: Bool = false) async throws -> Stack {
        let schema = try StoreSchema(id: schemaID, version: PrivateStore.deviceLifecycleWriterSchemaVersion, minimumReadableVersion: 1)
        let store = PrivateStore(rootURL: root, installationID: scope.installationID, clock: clock, writerAuthorized: true)
        guard case .ready = try await store.open(schema) else { throw PairingFixtureError.fixture }
        let access = PairingVaultInputAdmission(source: source, clock: clock)
        let vault = try ScopedVault(keychain: keychain, clock: clock,
                                   inputAccess: usesRawInputAdapter ? source : access)
        let repo = DeviceConnectivityRepository(store: store, schema: schema, installation: scope.installationID,
            vault: vault, authority: owner, authorityID: authorityID, clock: clock)
        let readTarget = target
        let importer = DevicePairingRecordImporter(repository: repo, vault: vault, inputs: access, clock: clock) { _ in
            await readTarget.read()
        }
        return Stack(store: store, repository: repo, workflow: PairingFileImport(clock: clock) { input, expected in
            try await importer.importRecord(input, expected: expected)
        })
    }

    func context() -> DeviceRequestContext {
        .init(operation: .init(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID())),
              scope: scope, generations: generations, deadline: .init(instant: .init(uptimeNanoseconds: 100)))
    }

    func input(_ data: Data, kind: PairingProtocol = .remotePairing, version: UInt16 = 1,
               claimedBytes: Data? = nil) throws -> PairingInput {
        let context = context()
        let handle = SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .pairing,
            purpose: .pairingCredential, operation: context.operation, scope: scope, generations: generations,
            deadline: context.deadline)
        source.insert(data, for: handle)
        let digest = try SHA256Digest(bytes: Data(SHA256.hash(data: claimedBytes ?? data)))
        return try PairingInput(input: handle, expectedPeer: device, protocolKind: kind,
            formatVersion: version, claimedDigest: .init(digest: digest), context: context)
    }

    func remoteFields(base64: Bool = false) throws -> [String: Any] {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x19, count: 32))
        let privateKey = key.rawRepresentation
        let publicKey = key.publicKey.rawRepresentation
        return ["identifier": "private-controller-0011", "private_key": base64 ? privateKey.base64EncodedString() : privateKey,
                "public_key": base64 ? publicKey.base64EncodedString() : publicKey,
                "private-unknown-key-0011": "private-opaque-value-0011"]
    }

    func lockdownFields() throws -> [String: Any] {
        let certificate = try rsaFixture("synthetic-cert.der")
        let privateKey = try rsaFixture("synthetic-key.pk8")
        return ["UDID": "private-lockdown-target-0011", "WiFiMACAddress": "02:00:00:00:00:11", "HostID": "private-host-0011",
                "SystemBUID": "private-system-0011", "EscrowBag": Data(), "DeviceCertificate": certificate,
                "HostCertificate": certificate, "RootCertificate": certificate, "HostPrivateKey": privateKey, "RootPrivateKey": privateKey]
    }

    func rsaFixture(_ name: String) throws -> Data {
        // Reuse the checked-in synthetic M06 RSA fixture. It carries no account or device material.
        let original = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Packages/ByStoreInfrastructure/Tests/Resources/BSTIDN0002")
        let root = ProcessInfo.processInfo.environment["BYSTORE_PAIRING_TEST_RSA_FIXTURES"].map { URL(fileURLWithPath: $0) } ?? original
        return try Data(contentsOf: root.appendingPathComponent(name))
    }

    func xml(_ fields: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
    }
}

private enum PairingFixtureError: Error { case fixture }

private final class PairingFixtureClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 1
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: time) } }
    func move(to time: UInt64) { lock.withLock { self.time = time } }
}

private actor PairingFixtureTarget {
    private var value: PairingImportTarget
    private(set) var reads = 0
    private var paused = false
    private var reached: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    init(_ value: PairingImportTarget) { self.value = value }
    func set(peer: PairingPeerBinding? = nil, generations: ContextGenerations? = nil, revision: UInt64? = nil) {
        value = .init(scope: value.scope, generations: generations ?? value.generations,
                      peer: peer ?? value.peer, selectionRevision: revision ?? value.selectionRevision)
    }
    func pause() { paused = true }
    func read() async -> PairingImportTarget {
        reads += 1
        if paused {
            await withCheckedContinuation { continuation in
                release = continuation
                reached?.resume()
                reached = nil
            }
        }
        return value
    }
    func waitUntilRead() async {
        guard release == nil else { return }
        await withCheckedContinuation { reached = $0 }
    }
    func resume() {
        paused = false
        release?.resume()
        release = nil
    }
}

private actor PairingFixtureOwner: DeviceRepositoryAuthority {
    private(set) var verifications = 0
    func verifiedPeer(for record: PairingRecordRef, storedIdentity: DeviceIdentitySnapshot?,
                      context: DeviceRequestContext) async throws -> DeviceIdentitySnapshot {
        verifications += 1
        return try DeviceIdentitySnapshot(peer: record.peer, model: nil, productType: nil, operatingSystemBuild: "fixture-0011",
                                          evidence: RedactedEvidence(level: .cryptographicallyVerified))
    }
    func drain(scope: Scope, generations: ContextGenerations, context: DeviceRequestContext) async throws {}
    func authorizeRetirement(_ record: PairingRecordRef, authorization: DeleteAuthorization) async throws {}
    func authorizeForget(_ revision: StoreRevision, context: DeviceRequestContext) async throws {}
}

private final class PairingFixtureInput: VaultSecretInputAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [SecretInput: Data] = [:]
    private var used: Set<UUID> = []
    private var cleanupFailure: Set<UUID> = []
    private var namespaces: [SecretInput: VaultNamespaceBinding] = [:]
    var consumed: Set<UUID> { lock.withLock { used } }

    func insert(_ data: Data, for input: SecretInput) { lock.withLock { pending[input] = data } }
    func namespace(_ binding: VaultNamespaceBinding, for input: SecretInput) {
        lock.withLock { namespaces[input] = binding }
    }
    func failCleanup(for input: UUID) { lock.withLock { _ = cleanupFailure.insert(input) } }
    func withSecretInput(_ input: SecretInput, authorization: VaultScope, at now: MonotonicInstant,
                         using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void) throws {
        let (data, namespace, fail) = try lock.withLock {
            guard let data = pending.removeValue(forKey: input) else { throw PairingFixtureError.fixture }
            used.insert(input.id)
            return (data, namespaces.removeValue(forKey: input), cleanupFailure.remove(input.id) != nil)
        }
        try data.withUnsafeBytes { try body($0, VaultInputBinding(issuer: input.issuer, namespace: namespace)) }
        if fail { throw NSError(domain: "private-cleanup-sentinel-0011", code: 4) }
    }
}

private final class PairingFixtureKeychain: ScopedVaultKeychainClient, @unchecked Sendable {
    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "byStore.synthetic-pairing-0011")
    private let lock = NSLock()
    private var records: [String: ScopedVaultKeychainRecord] = [:]
    private var additionsValue = 0
    private var deletionsValue = 0
    private var fail = false
    private var uncertain = false
    private var hideReadback = false
    private var callback: (@Sendable () -> Void)?
    var secrets: [Data] { lock.withLock { records.values.compactMap(\.secret) } }
    var additions: Int { lock.withLock { additionsValue } }
    var deletions: Int { lock.withLock { deletionsValue } }
    var failNext: Bool { get { lock.withLock { fail } } set { lock.withLock { fail = newValue } } }
    var uncertainNext: Bool { get { lock.withLock { uncertain } } set { lock.withLock { uncertain = newValue } } }
    var afterAdd: (@Sendable () -> Void)? { get { lock.withLock { callback } } set { lock.withLock { callback = newValue } } }

    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        lock.withLock {
            additionsValue += 1
            if fail {
                fail = false
                return .status(errSecInteractionNotAllowed)
            }
            guard records[account] == nil else { return .status(errSecDuplicateItem) }
            let attributes = ScopedVaultKeychainAttributes(itemClass: kSecClassGenericPassword as String,
                serviceIdentifier: policy.serviceIdentifier, account: account,
                accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String, synchronizable: false, accessGroup: nil)
            records[account] = ScopedVaultKeychainRecord(metadata: metadata, secret: Data(secret), attributes: attributes)
            callback?()
            callback = nil
            if uncertain {
                uncertain = false
                hideReadback = true
                return .uncertainAfterPossibleCommit(errSecNotAvailable)
            }
            return .status(errSecSuccess)
        }
    }

    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        lock.withLock {
            if hideReadback {
                hideReadback = false
                return .failure(errSecNotAvailable)
            }
            guard let record = records[account] else { return .failure(errSecItemNotFound) }
            return .success(.init(metadata: record.metadata, secret: includeSecret ? record.secret : nil,
                                  attributes: record.attributes))
        }
    }

    func delete(account: String) -> OSStatus {
        lock.withLock {
            deletionsValue += 1
            return errSecAuthFailed
        }
    }

    func inventoryMetadata(afterAccount: String?, limit: Int) -> ScopedVaultKeychainInventoryResult {
        lock.withLock {
            let accounts = records.keys.sorted().filter { account in
                afterAccount.map { $0 < account } ?? true
            }
            let items = accounts.prefix(limit).compactMap { records[$0] }.map {
                ScopedVaultKeychainInventoryItem(metadata: $0.metadata, attributes: $0.attributes)
            }
            return .page(items: items, revision: UInt64(additionsValue + 1),
                         nextAccount: accounts.count > limit ? accounts[limit - 1] : nil)
        }
    }
}
