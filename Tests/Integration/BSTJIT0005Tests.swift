@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTJIT0005Tests: XCTestCase {
    func testPersonalizedImageRetainsExactImageTrustcacheAndManifestInOrder() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let fixture = try await Fixture(f, store: store)
        let m08 = fixture.assetsOwner()
        let subject = fixture.workflow(m08)
        let revision = try await f.revision(store)
        let staged = try await subject.stage(fixture.selection, policy: AcquisitionPolicy())
        XCTAssertEqual(staged.plan.target, fixture.selection.target)
        XCTAssertEqual(staged.plan.operatingSystemBuild, fixture.selection.operatingSystemBuild)
        XCTAssertEqual(staged.plan.architecture, fixture.selection.architecture)
        XCTAssertEqual(staged.plan.personalization, .required)
        XCTAssertEqual(staged.plan.image.reference, fixture.records[0].reference)
        XCTAssertEqual(staged.plan.trustcache?.reference, fixture.records[1].reference)
        XCTAssertEqual(staged.plan.manifest?.reference, fixture.records[2].reference)
        XCTAssertNil(staged.legacySignature)
        let sequence = await m08.trace
        XCTAssertEqual(sequence, fixture.records.flatMap { [.acquired($0.role), .verified($0.role)] })
        let active = await m08.activeCount
        XCTAssertEqual(active, 3)
        for text in [String(describing: staged), String(reflecting: staged), String(reflecting: fixture.selection)] {
            XCTAssertFalse(text.contains(Fixture.privatePeer))
            XCTAssertFalse(text.contains(Fixture.privateOrigin))
            XCTAssertFalse(text.contains(fixture.records[0].reference.storageReferenceID.uuidString))
        }
        await subject.release(staged)
        let finalTrace = await m08.trace
        XCTAssertEqual(finalTrace.suffix(3), fixture.records.reversed().map { .released($0.role) })
        let remaining = await m08.activeCount
        let after = try await f.revision(store)
        XCTAssertEqual(remaining, 0)
        XCTAssertEqual(after, revision)
        try await store.close()
    }

    func testLegacyProtectedSelectionsKeepSignatureSeparateFromPersonalizedManifest() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let fixture = try await Fixture(f, store: store, legacy: true)
        let m08 = fixture.assetsOwner()
        let subject = fixture.workflow(m08)
        let staged = try await subject.stage(fixture.selection, policy: AcquisitionPolicy())
        XCTAssertEqual(staged.plan.personalization, .notRequired)
        XCTAssertEqual(staged.plan.image.reference, fixture.records[0].reference)
        XCTAssertEqual(staged.legacySignature?.reference, fixture.records[1].reference)
        XCTAssertNil(staged.plan.trustcache)
        XCTAssertNil(staged.plan.manifest)
        XCTAssertEqual(fixture.selection.operatingSystemMajor, 16)
        let trace = await m08.trace
        XCTAssertEqual(trace, [.acquired(.image), .verified(.image), .acquired(.signature), .verified(.signature)])
        await subject.release(staged)
        try await store.close()
    }

    func testRejectsWrongBuildArchitectureShapeAndAliasedAssetsBeforeBorrowing() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let fixture = try await Fixture(f, store: store)
        let s = fixture.selection
        func construct(_ major: Int = 17, _ build: String = "23A900",
                       _ arch: String = "arm64e", _ inputs: DdiAcquisition.Inputs? = nil) throws {
            _ = try DdiAcquisition.Selection(target: s.target, operatingSystemMajor: major,
                operatingSystemBuild: build, architecture: DeveloperArchitecture(arch), inputs: inputs ?? s.inputs)
        }
        await expect(.invalidInput) { try construct(16) }
        await expect(.invalidInput) { try construct(17, "UNKNOWN-BUILD") }
        await expect(.invalidInput) { try construct(17, "23A900", "x86_64") }
        let file = fixture.records[0].asset
        let trustcache = fixture.records[1].asset
        await expect(.invalidInput) { try construct(17, "23A900", "arm64e", .legacy(image: file, signature: trustcache)) }
        await expect(.invalidInput) {
            try construct(17, "23A900", "arm64e", .personalized(image: file, trustcache: trustcache, manifest: trustcache))
        }
        let changed = try Fixture.spec(
            for: fixture.records[2].reference, context: s.target.capabilityRequest.context,
            source: .localSelection(UUID()), generations: .init(device: .init(rawValue: 80), pairing: .init(rawValue: 2))
        )
        let otherAsset = try Fixture.asset(input: changed)
        await expect(.staleGeneration) {
            try construct(17, "23A900", "arm64e", .personalized(image: file, trustcache: trustcache, manifest: otherAsset))
        }
        await expect(.integrityFailure) { _ = try DdiAcquisition.Asset(input: changed, origin: file.origin) }
        try await store.close()
    }

    func testRequiresAuthenticatedOriginAndExactSizeBeforeAnyAcquisition() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let fixture = try await Fixture(f, store: store)
        let m08 = fixture.assetsOwner()
        let subject = fixture.workflow(m08)
        let size = try XCTUnwrap(fixture.records.map(\.reference.byteCount).max())
        await expect(.invalidInput) {
            _ = try await subject.stage(fixture.selection, policy: AcquisitionPolicy(maximumCompressedBytes: size - 1))
        }
        let calls = await m08.trace
        XCTAssertTrue(calls.isEmpty)
        let exact = try await subject.stage(fixture.selection, policy: AcquisitionPolicy(maximumCompressedBytes: size))
        await subject.release(exact)
        let input = try Fixture.spec(for: fixture.records[0].reference, context: fixture.selection.target.capabilityRequest.context,
            source: .remote(URL(string: "http://\(Fixture.privateOrigin)/image")!))
        await expect(.integrityFailure) { _ = try Fixture.asset(input: input) }
        try await store.close()
    }

    func testRevocationBetweenComponentsDrainsBorrowersWithoutPublishingFallback() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let fixture = try await Fixture(f, store: store)
        let m08 = fixture.assetsOwner()
        let authority = AuthorityReader(approvedReads: 4)
        let subject = fixture.workflow(m08) { selection in await authority.read(selection) }
        await expect(.userRejected) { _ = try await subject.stage(fixture.selection, policy: AcquisitionPolicy()) }
        let trace = await m08.trace
        let active = await m08.activeCount
        XCTAssertEqual(trace, [.acquired(.image), .verified(.image), .acquired(.trustcache), .verified(.trustcache),
                               .released(.trustcache), .released(.image)])
        XCTAssertEqual(active, 0)
        try await store.close()
    }

    func testCorruptOrUntrustedSupportAssetPreservesLastGoodAfterReopen() async throws {
        for mode in [AssetsOwner.Mode.untrusted, .substitutedDigest] {
            let f = try ArtifactRepositoryFixture()
            defer { f.cleanup() }
            let store = try await f.open()
            let fixture = try await Fixture(f, store: store)
            let m08 = fixture.assetsOwner(mode: mode)
            let subject = fixture.workflow(m08)
            let before = try await f.revision(store)
            await expect(.integrityFailure) { _ = try await subject.stage(fixture.selection, policy: AcquisitionPolicy()) }
            let trace = await m08.trace
            let active = await m08.activeCount
            XCTAssertFalse(trace.contains(.acquired(.manifest)))
            XCTAssertEqual(trace.suffix(2), [.released(.trustcache), .released(.image)])
            XCTAssertEqual(active, 0)
            try await store.close()
            let reopened = try await f.open()
            let after = try await f.revision(reopened)
            XCTAssertEqual(after, before)
            let owner = f.owner(reopened)
            let key = try ArtifactOwnershipRecord(subject: .acquired(fixture.records[0].reference),
                file: fixture.records[0].file).key
            let stored = try await owner.historical(key, scope: f.scope, generations: f.generations, deadline: f.deadline)
            guard case .artifactOwnership(let preserved) = stored?.record else { return XCTFail("Missing retained input") }
            XCTAssertEqual(preserved.file, fixture.records[0].file)
            XCTAssertFalse(preserved.retired)
            try await reopened.close()
        }
    }

    func testChangedDeviceAndExpiredOwnerObservationFailBeforeBorrowing() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let fixture = try await Fixture(f, store: store)
        let m08 = fixture.assetsOwner()
        let alteredPeer = try fixture.liveTarget(peerName: "UNRELATED-DEVICE")
        let wrongDevice = fixture.workflow(m08) { selection in
            .approved(selection: selection, currentTarget: alteredPeer, operatingSystemMajor: selection.operatingSystemMajor)
        }
        await expect(.staleGeneration) { _ = try await wrongDevice.stage(fixture.selection, policy: AcquisitionPolicy()) }
        let expiredOwner = try fixture.liveTarget(deadline: MonotonicDeadline(instant: .init(uptimeNanoseconds: 10)))
        let expired = fixture.workflow(m08) { selection in
            .approved(selection: selection, currentTarget: expiredOwner, operatingSystemMajor: selection.operatingSystemMajor)
        }
        do {
            let unsupported = try await expired.stage(fixture.selection, policy: AcquisitionPolicy())
            await expired.release(unsupported)
            XCTFail("An expired current target observation must not authorize acquisition")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        let trace = await m08.trace
        XCTAssertTrue(trace.isEmpty)
        try await store.close()
    }

    func testCancellationAfterAcquisitionReleasesOnlyOwnedClaim() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let fixture = try await Fixture(f, store: store)
        let m08 = fixture.assetsOwner(mode: .cancelAfterAcquire)
        let subject = fixture.workflow(m08)
        let work = Task { try await subject.stage(fixture.selection, policy: AcquisitionPolicy()) }
        await expect(.cancelled) { _ = try await work.value }
        let trace = await m08.trace
        let active = await m08.activeCount
        XCTAssertEqual(trace, [.acquired(.image), .released(.image)])
        XCTAssertEqual(active, 0)
        try await store.close()
    }

    func testStorageFailureAndUncertainSourceNeverBeginLaterComponents() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let fixture = try await Fixture(f, store: store)
        let m08 = fixture.assetsOwner(mode: .storageFailure)
        let subject = fixture.workflow(m08)
        let before = try await f.revision(store)
        await expect(.persistenceFailure) {
            _ = try await subject.stage(fixture.selection, policy: AcquisitionPolicy())
        }
        let trace = await m08.trace
        XCTAssertEqual(trace, [.acquired(.image), .verified(.image), .acquired(.trustcache), .released(.image)])
        let unavailable = fixture.workflow(m08) { _ in .unavailable }
        await expect(.unavailable) {
            _ = try await unavailable.stage(fixture.selection, policy: AcquisitionPolicy())
        }
        let settled = await m08.trace
        let after = try await f.revision(store)
        XCTAssertEqual(settled, trace)
        XCTAssertEqual(after, before)
        try await store.close()
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> Void) async {
        do { try await work(); XCTFail("Expected typed rejection") }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code)
            for diagnostic in [String(describing: failure), String(reflecting: failure)] {
                XCTAssertFalse(diagnostic.contains(Fixture.privatePeer))
                XCTAssertFalse(diagnostic.contains(Fixture.privateOrigin))
                if let operation = failure.operationID {
                    XCTAssertFalse(diagnostic.contains(operation.rawValue.uuidString))
                }
            }
        }
        catch { XCTFail("Unexpected error type: \(type(of: error))") }
    }
}

private enum Role: String, Sendable { case image, signature, trustcache, manifest }

private struct Record: Sendable {
    let role: Role
    let asset: DdiAcquisition.Asset
    let reference: ArtifactRef
    let file: ProtectedFileReference
}

private struct Fixture: Sendable {
    static let privatePeer = "PRIVATE-CURRENT-IMAGE-PEER"
    static let privateOrigin = "images-private.example.test"
    let clock: ArtifactRepositoryClock
    let owner: ArtifactsRepository
    let selection: DdiAcquisition.Selection
    let records: [Record]

    init(_ storage: ArtifactRepositoryFixture, store: PrivateStore, legacy: Bool = false) async throws {
        clock = storage.clock
        owner = storage.owner(store)
        let device = DeviceID(UUID())
        let scope = try Scope(installationID: storage.installation, deviceID: device)
        let context = DeviceRequestContext(operation: storage.newOperation(), scope: scope,
            generations: .init(device: .init(rawValue: 1), pairing: .init(rawValue: 2)), deadline: storage.deadline)
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 14, count: 32))
        let peer = PairingPeerBinding(deviceID: device, protocolKind: legacy ? .lockdown : .remotePairing,
            liveIdentifier: try .init(Self.privatePeer), publicKeyFingerprint: .init(digest: digest))
        let identity = try DeviceIdentitySnapshot(peer: peer, model: "Image fixture", productType: "Fixture1,1",
            operatingSystemBuild: legacy ? "20A700" : "23A900", evidence: RedactedEvidence(level: .cryptographicallyVerified))
        let key = try CapabilityKey(backend: DeviceBackendRevision(identifier: "fixture", revision: "1"),
            artifactDigest: digest, osBuild: identity.operatingSystemBuild, deviceFamily: "Fixture", protocolKind: peer.protocolKind,
            route: .usb, service: .init("image-query"), featureVariant: "fixture")
        let capability = try CapabilityRequest(target: device, capability: .developerImageQuery, key: key, context: context)
        let arch = try DeveloperArchitecture("arm64e")
        let target = try DeveloperTarget(identity: identity, architecture: arch,
            personalization: legacy ? .notRequired : .required, capabilityRequest: capability)
        var inputs: [Record] = []
        let roles: [Role] = legacy ? [.image, .signature] : [.image, .trustcache, .manifest]
        for role in roles {
            let setup = storage.newOperation()
            let (reference, file) = try await storage.place(Data("verified fixture \(role.rawValue)".utf8),
                operation: setup, kind: "developer-" + role.rawValue)
            _ = try await owner.publish(ArtifactOwnershipRecord(subject: .acquired(reference), file: file),
                operation: setup, expected: storage.revision(store), batchID: UUID(), deadline: storage.deadline)
            let source: AcquisitionSource = legacy ? .localSelection(UUID())
                : .remote(URL(string: "https://\(Self.privateOrigin)/\(role.rawValue)")!)
            let input = try Self.spec(for: reference, context: context, source: source)
            inputs.append(Record(role: role, asset: try Self.asset(input: input), reference: reference, file: file))
        }
        records = inputs
        let assets: DdiAcquisition.Inputs = legacy ? .legacy(image: inputs[0].asset, signature: inputs[1].asset)
            : .personalized(image: inputs[0].asset, trustcache: inputs[1].asset, manifest: inputs[2].asset)
        selection = try DdiAcquisition.Selection(target: target, operatingSystemMajor: legacy ? 16 : 17,
            operatingSystemBuild: identity.operatingSystemBuild, architecture: arch, inputs: assets)
    }

    func assetsOwner(mode: AssetsOwner.Mode = .normal) -> AssetsOwner {
        AssetsOwner(owner: owner, records: records, clock: clock, mode: mode)
    }

    func workflow(_ assets: AssetsOwner, authority: @escaping DdiAcquisition.ReadAuthority = { selection in
        .approved(selection: selection, currentTarget: selection.target, operatingSystemMajor: selection.operatingSystemMajor)
    }) -> DdiAcquisition {
        DdiAcquisition(readAuthority: authority, acquire: { try await assets.acquire($0, $1) },
            verify: { try await assets.verify($0, $1) }, release: { await assets.release($0) }, clock: clock)
    }

    func liveTarget(peerName: String? = nil, deadline: MonotonicDeadline? = nil) throws -> DeveloperTarget {
        let original = selection.target
        let originalCapability = original.capabilityRequest
        let originalContext = originalCapability.context
        let peer = original.identity.peer
        let newPeer = try peerName.map {
            PairingPeerBinding(deviceID: peer.deviceID, protocolKind: peer.protocolKind,
                liveIdentifier: try .init($0), publicKeyFingerprint: peer.publicKeyFingerprint)
        } ?? peer
        let identity = try DeviceIdentitySnapshot(peer: newPeer, model: nil, productType: nil,
            operatingSystemBuild: original.operatingSystemBuild, evidence: original.identity.evidence)
        let context = DeviceRequestContext(operation: originalContext.operation, scope: originalContext.scope,
            generations: originalContext.generations, deadline: deadline ?? originalContext.deadline)
        let capability = try CapabilityRequest(target: original.deviceID, capability: .developerImageQuery,
            key: originalCapability.key, context: context)
        return try DeveloperTarget(identity: identity, architecture: original.architecture, personalization: original.personalization,
                                   capabilityRequest: capability)
    }

    static func spec(
        for reference: ArtifactRef, context: DeviceRequestContext, source: AcquisitionSource,
        generations: ContextGenerations? = nil
    ) throws -> AcquisitionSpec {
        let digest = reference.id.digest
        return try AcquisitionSpec(download: DownloadIdentity(downloadID: .init(UUID()), requestFingerprint: .init(digest: digest.digest)),
            operation: context.operation, scope: context.scope, generations: generations ?? context.generations, source: source,
            expectedDigest: digest, expectedByteCount: reference.byteCount, deadline: context.deadline)
    }

    static func asset(input: AcquisitionSpec) throws -> DdiAcquisition.Asset {
        let digest = try XCTUnwrap(input.expectedDigest)
        let origin = try DeveloperImageOrigin(source: input.source,
            evidence: RedactedEvidence(level: .cryptographicallyVerified, expectedDigest: digest.digest, actualDigest: digest.digest),
            expectedDigest: digest)
        return try DdiAcquisition.Asset(input: input, origin: origin)
    }
}

private actor AssetsOwner {
    enum Mode: Sendable { case normal, untrusted, substitutedDigest, cancelAfterAcquire, storageFailure }
    enum Event: Equatable, Sendable { case acquired(Role), verified(Role), released(Role) }
    let owner: ArtifactsRepository
    let records: [Record]
    let clock: ArtifactRepositoryClock
    let mode: Mode
    private var active: [UUID: (Record, OriginalPayloadLease)] = [:]
    private(set) var trace: [Event] = []
    var activeCount: Int { active.count }

    init(owner: ArtifactsRepository, records: [Record], clock: ArtifactRepositoryClock, mode: Mode) {
        self.owner = owner
        self.records = records
        self.clock = clock
        self.mode = mode
    }

    func acquire(_ input: AcquisitionSpec, _ policy: AcquisitionPolicy) async throws -> ArtifactLease {
        try input.validate(policy: policy, operation: input.operation, scope: input.scope, generations: input.generations, at: clock.now())
        let record = try XCTUnwrap(records.first { $0.asset.input == input })
        trace.append(.acquired(record.role))
        if mode == .storageFailure && record.role == .trustcache {
            throw Failure(classification: FailureClassification(domain: .persistence, code: .persistenceFailure,
                phase: .acquiring, retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead),
                operationID: input.operation.operationID, attemptID: input.operation.attemptID, scope: input.scope)
        }
        let request = try OriginalPayloadRequest(artifactID: record.reference.id, byteCount: record.reference.byteCount,
            operation: input.operation, scope: record.file.scope, generations: record.file.generations, deadline: input.deadline)
        let retained = try await owner.retainOriginal(request)
        let original = try XCTUnwrap(retained)
        var reference = original.lease.artifact
        if mode == .substitutedDigest && record.role == .trustcache {
            let other = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 126, count: 32))
            reference = try ArtifactRef(id: .init(digest: .init(digest: other), kind: reference.id.kind),
                byteCount: reference.byteCount, storageReferenceID: reference.storageReferenceID)
        }
        let lease = try ArtifactLease(id: UUID(), artifact: reference, operation: input.operation, scope: input.scope,
            generations: input.generations, deadline: input.deadline, issuedAt: clock.now())
        active[lease.id] = (record, original)
        if mode == .cancelAfterAcquire { withUnsafeCurrentTask { $0?.cancel() } }
        return lease
    }

    func verify(_ lease: ArtifactLease, _ asset: DdiAcquisition.Asset) throws -> VerificationReport {
        let entry = try XCTUnwrap(active[lease.id])
        XCTAssertEqual(entry.0.asset, asset)
        trace.append(.verified(entry.0.role))
        let dimensions = VerificationDimension.mandatoryLocal.union([.externalTrust])
        let policy = try VerificationPolicy(revision: 1, requiredDimensions: dimensions)
        let findings = try dimensions.map { dimension -> VerificationFinding in
            if dimension == .externalTrust && mode == .untrusted && entry.0.role == .trustcache {
                return try VerificationFinding(dimension: dimension, status: .failed, failureCode: .integrityFailure)
            }
            return try VerificationFinding(dimension: dimension, status: .passed,
                evidence: RedactedEvidence(level: .cryptographicallyVerified))
        }
        return try VerificationReport(artifact: lease.artifact, policy: policy, findings: findings)
    }

    func release(_ lease: ArtifactLease) async {
        guard let (record, original) = active.removeValue(forKey: lease.id) else { return }
        await owner.releaseOriginal(original)
        trace.append(.released(record.role))
    }
}

private actor AuthorityReader {
    private let approvedReads: Int
    private var reads = 0

    init(approvedReads: Int) { self.approvedReads = approvedReads }

    func read(_ selection: DdiAcquisition.Selection) -> DdiAcquisition.Authority {
        reads += 1
        guard reads <= approvedReads else { return .revoked }
        return .approved(selection: selection, currentTarget: selection.target, operatingSystemMajor: selection.operatingSystemMajor)
    }
}
