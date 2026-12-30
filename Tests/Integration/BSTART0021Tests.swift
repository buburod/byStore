@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest
import ZIPFoundation

@MainActor
final class BSTART0021Tests: XCTestCase {
    func testOriginalIPAAndResignedDirectoryEachUseTheirOwnExactLeaseAndDestination() async throws {
        for (category, format, destination) in [
            (CacheUsageCategory.originals, PackageFormat.ipa, ArtifactExportDestination.shareBridge),
            (.resigned, .applicationBundleArchive, .documentPicker)
        ] {
            let fixture = try await SharingFixture(category: category)
            defer { fixture.storage.cleanup() }
            let probe = SharingProbe(fixture)
            let policy = try fixture.policy(format, destination: destination)
            let result = try await fixture.share(probe, policy: policy)
            XCTAssertEqual(result.subjectIDs, [.artifact(fixture.artifact.id)])
            XCTAssertEqual(result.effectID, fixture.effect)
            let calls = await probe.calls
            let sent = await probe.admittedPolicy
            XCTAssertEqual(calls, ["retain", "inspect", "handoff", "release"])
            XCTAssertEqual(sent, policy)
            let unchanged = try await fixture.read()
            XCTAssertEqual(unchanged, fixture.bytes)
        }
    }

    func testLegacyIdentityAndOwnerClassifiedPrivateKeyRefuseTheWholePayload() async throws {
        for content in [SharingFixture.Content.legacy, .legacyCertificate, .key, .unclassified] {
            let fixture = try await SharingFixture(content: content)
            defer { fixture.storage.cleanup() }
            let probe = SharingProbe(fixture)
            let policy = try fixture.policy(.ipa)
            await expect(.userRejected, operation: fixture.operation) {
                _ = try await fixture.share(probe, policy: policy)
            }
            let calls = await probe.calls
            XCTAssertEqual(calls, ["retain", "inspect", "release"])
            let unchanged = try await fixture.read()
            XCTAssertEqual(unchanged, fixture.bytes)
        }
    }

    func testCompleteBoundedArchiveInventoryCanIncludeALongOrdinaryResourcePath() async throws {
        let fixture = try await SharingFixture(content: .longPath)
        defer { fixture.storage.cleanup() }
        let probe = SharingProbe(fixture)
        _ = try await fixture.share(probe, policy: fixture.policy(.ipa))
        let calls = await probe.calls
        XCTAssertEqual(calls, ["retain", "inspect", "handoff", "release"])
    }

    func testIncompleteAndMismatchedReadbackReleaseOnlyTheOwnedLease() async throws {
        let fixture = try await SharingFixture()
        defer { fixture.storage.cleanup() }
        for fault in [SharingProbe.Fault.incomplete, .wrongDigest, .otherFormat] {
            let probe = SharingProbe(fixture, fault: fault)
            await expect(.integrityFailure, operation: fixture.operation) {
                _ = try await fixture.share(probe, policy: fixture.policy(.ipa))
            }
            let calls = await probe.calls
            XCTAssertEqual(calls, ["retain", "inspect", "release"])
        }
    }

    func testPinnedItemsNeverReachPhysicalDeletion() async throws {
        let fixture = try await SharingFixture()
        defer { fixture.storage.cleanup() }
        let probe = SharingProbe(fixture)
        let workflow = fixture.workflow(probe)
        let pinned = try fixture.snapshot(lease: .activeOrDraining)
        XCTAssertThrowsError(try workflow.prepareDeletion(fixture.resource.key, from: pinned)) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }
        let uncertain = try fixture.snapshot(lease: .unavailable)
        XCTAssertThrowsError(try workflow.prepareDeletion(fixture.resource.key, from: uncertain))
        let admissible = try workflow.prepareDeletion(fixture.resource.key, from: fixture.snapshot(lease: .unleased))
        XCTAssertEqual(admissible.targets.map(\.resource), [fixture.resource])

        let original = fixture.file
        let backup = try ProtectedFileReference(id: UUID(), rootID: original.rootID, owner: .backup,
            operation: original.operation, scope: original.scope, generations: original.generations,
            digest: original.digest, byteCount: original.byteCount, revision: original.revision)
        let backupResource = try RecoveryResource(partition: .init(family: .backupState, scope: backup.scope,
            storage: .files(rootID: backup.rootID)), reference: .file(backup))
        let backupEntry = try CacheMaintenanceEntry(storage: .init(resource: backupResource, state: .promoted,
            generation: .current, lease: .unleased), category: .backups, retention: .individual)
        let backupSnapshot = try CacheMaintenanceSnapshot(revision: fixture.revision, coveredScopes: [original.scope],
            entries: [backupEntry])
        XCTAssertThrowsError(try workflow.prepareDeletion(backupResource.key, from: backupSnapshot)) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }
        let unchanged = try await fixture.read()
        XCTAssertEqual(unchanged, fixture.bytes)
        let calls = await probe.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testStaleContextCancellationAndExpiryStopBeforeHandoff() async throws {
        let fixture = try await SharingFixture()
        defer { fixture.storage.cleanup() }
        let stale = SharingProbe(fixture, fault: .staleAfterInspect)
        let policy = try fixture.policy(.ipa)
        await expect(.staleGeneration, operation: fixture.operation) { _ = try await fixture.share(stale, policy: policy) }
        let cancelled = SharingProbe(fixture, fault: .cancelAfterInspect)
        let child = Task { try await fixture.share(cancelled, policy: policy) }
        await expect(.cancelled, operation: fixture.operation, certainty: .cancelled) { _ = try await child.value }
        let unstarted = SharingProbe(fixture)
        let expired = try fixture.policy(.ipa, deadline: .init(instant: fixture.storage.clock.now()))
        await expect(.deadlineExceeded, operation: fixture.operation) { _ = try await fixture.share(unstarted, policy: expired) }
        let staleCalls = await stale.calls
        let cancelledCalls = await cancelled.calls
        let unstartedCalls = await unstarted.calls
        XCTAssertEqual(staleCalls, ["retain", "inspect", "release"])
        XCTAssertEqual(cancelledCalls, ["retain", "inspect", "release"])
        XCTAssertTrue(unstartedCalls.isEmpty)
    }

    func testAnUnconfirmedHandoffRetainsTheOriginalLeaseForReconciliation() async throws {
        let fixture = try await SharingFixture()
        defer { fixture.storage.cleanup() }
        for fault in [SharingProbe.Fault.partial, .wrongEffect] {
            let probe = SharingProbe(fixture, fault: fault)
            await expect(.unknownOutcome, operation: fixture.operation, certainty: .unknown) {
                _ = try await fixture.share(probe, policy: fixture.policy(.ipa))
            }
            let calls = await probe.calls
            XCTAssertEqual(calls, ["retain", "inspect", "handoff"])
            let lease = await probe.retained
            XCTAssertEqual(lease?.artifact, fixture.artifact)
            XCTAssertEqual(lease?.operation, fixture.operation)
            await probe.drain()
        }
        let unchanged = try await fixture.read()
        XCTAssertEqual(unchanged, fixture.bytes)
    }

    private func expect(_ code: FailureCode, operation: OperationIdentity? = nil, certainty: EffectCertainty = .unavailable,
                        line: UInt = #line, _ body: () async throws -> Void) async {
        do { try await body(); XCTFail("Expected typed refusal", line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, line: line)
            XCTAssertEqual(failure.effectCertainty, certainty, line: line)
            if let operation { XCTAssertEqual(failure.operationID, operation.operationID, line: line) }
            if certainty == .unknown { XCTAssertEqual(failure.recoveryAction, .reconcileEffect, line: line) }
            XCTAssertFalse(String(reflecting: failure).contains("private-cached-identity"), line: line)
        } catch { XCTFail("Expected Failure, got \(type(of: error))", line: line) }
    }
}

private struct SharingFixture: Sendable {
    enum Content: Sendable { case ordinary, legacy, legacyCertificate, key, unclassified, longPath }
    let storage: ArtifactRepositoryFixture
    let owner: ArtifactsRepository
    let revision: StoreRevision
    let category: CacheUsageCategory
    let bytes: Data
    let file: ProtectedFileReference
    let artifact: ArtifactRef
    let resource: RecoveryResource
    let operation: OperationIdentity
    let context: FrozenContext
    let maintenance: CacheMaintenance
    let content: Content
    let effect = EffectID(UUID())
    let recipient = UUID()

    init(category: CacheUsageCategory = .originals, content: Content = .ordinary) async throws {
        let storage = try ArtifactRepositoryFixture()
        self.storage = storage
        self.category = category
        self.content = content
        do {
            let archive = try Archive(accessMode: .create)
            try Self.append("Payload/Example.app/Info.plist", data: Data("controlled plist".utf8), archive: archive)
            let privateMarker = Data("private-cached-identity".utf8)
            switch content {
            case .ordinary:
                try Self.append("Payload/Example.app/Artwork.txt", data: Data("application asset".utf8), archive: archive)
            case .legacy:
                try Self.append("Payload/Example.app/ALTCertificate.p12", data: privateMarker, archive: archive)
            case .legacyCertificate:
                try Self.append("Payload/Example.app/ALTCertificate.der", data: privateMarker, archive: archive)
            case .key, .unclassified:
                try Self.append("Payload/Example.app/opaque.data", data: privateMarker, archive: archive)
            case .longPath:
                let path = "Payload/Example.app/" + Array(repeating: String(repeating: "a", count: 100), count: 6).joined(separator: "/")
                try Self.append(path + "/asset.txt", data: Data("ordinary bounded resource".utf8), archive: archive)
            }
            bytes = try XCTUnwrap(archive.data)
            let store = try await storage.open()
            owner = storage.owner(store)
            let origin = storage.newOperation()
            (artifact, file) = try await storage.place(bytes, operation: origin, kind: category == .originals ? "ipa" : "signed-ipa")
            let request = try OriginalPayloadRequest(artifactID: artifact.id, byteCount: artifact.byteCount,
                operation: origin, scope: file.scope, generations: file.generations, deadline: storage.deadline)
            _ = try await owner.rememberOriginal(artifact, file: file, request: request,
                                               expected: storage.revision(store), batchID: UUID())
            revision = try await storage.revision(store)
            resource = try RecoveryResource(partition: .init(family: .artifactFiles, scope: file.scope,
                storage: .files(rootID: storage.rootID)), reference: .file(file))
            operation = storage.newOperation()
            context = try FrozenContext(operationID: operation.operationID, scope: file.scope,
                configurationRevision: .init(rawValue: 1), generations: file.generations,
                deadline: .init(instant: Date(timeIntervalSince1970: 2_000_000_000)), interactionPolicy: .foreground)
            let recovery = try ResourceRecoveryStore(store: store, schema: storage.schema,
                clock: storage.clock, protectedFiles: storage.files)
            maintenance = CacheMaintenance(persistence: recovery, clock: storage.clock) { _, _ in
                XCTFail("Planning a cache deletion dispatched a proposal")
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            storage.cleanup()
            throw error
        }
    }

    static func append(_ path: String, data: Data, archive: Archive) throws {
        try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) {
            offset, length in data.subdata(in: Int(offset)..<(Int(offset) + length))
        }
    }

    func policy(_ format: PackageFormat, destination: ArtifactExportDestination = .documentPicker,
                deadline: MonotonicDeadline? = nil) throws -> ArtifactExportPolicy {
        try ArtifactExportPolicy(recipientID: recipient, destination: destination, format: format,
            explicitConsent: true, deadline: deadline ?? storage.deadline)
    }

    func snapshot(lease: RecoveryStorageEntry.Lease = .unleased) throws -> CacheMaintenanceSnapshot {
        let entry = try CacheMaintenanceEntry(storage: .init(resource: resource, state: .promoted, generation: .current,
            lease: lease), category: category, retention: .individual)
        return try CacheMaintenanceSnapshot(revision: revision, coveredScopes: [context.scope], entries: [entry])
    }

    func workflow(_ probe: SharingProbe) -> CacheItemExportAndSharing {
        CacheItemExportAndSharing(clock: storage.clock, current: { _ in try await probe.current() },
            retain: { try await probe.retain($0, revision: $1, operation: $2, deadline: $3) },
            inspect: { try await probe.inspect($0, format: $1) },
            release: { await probe.release($0) },
            handoff: { try await probe.handoff($0, policy: $1, effect: $2) }, maintenance: maintenance)
    }

    func share(_ probe: SharingProbe, policy: ArtifactExportPolicy) async throws -> EffectReceipt {
        try await workflow(probe).share(resource.key, from: snapshot(), operation: operation, context: context,
                                        policy: policy, effect: effect)
    }

    func read() async throws -> Data {
        let access = try FileScope(rootID: file.rootID, owner: file.owner, operation: file.operation,
            scope: file.scope, generations: file.generations, allowedActions: [.read], deadline: storage.deadline)
        let receipt = try await storage.files.files(.read(file, leaseDeadline: storage.deadline), authorization: access)
        guard case .readLease(let lease) = receipt.outcome else { throw CocoaError(.fileReadUnknown) }
        let box = SharingBytes()
        try await storage.files.withBorrowedFile(lease, authorization: access) { box.set(Data($0)) }
        return box.data()
    }
}

private actor SharingProbe {
    enum Fault: Sendable { case incomplete, wrongDigest, otherFormat, staleAfterInspect, cancelAfterInspect, partial, wrongEffect }
    let fixture: SharingFixture
    let fault: Fault?
    var calls: [String] = []
    var admittedPolicy: ArtifactExportPolicy?
    var retained: ArtifactLease? { borrowed?.lease }
    private var borrowed: OriginalPayloadLease?
    private var digest: ByStoreDomain.SHA256Digest?

    init(_ fixture: SharingFixture, fault: Fault? = nil) {
        self.fixture = fixture
        self.fault = fault
    }

    func current() throws -> FrozenContext {
        let context = fixture.context
        if fault == .staleAfterInspect && calls.contains("inspect") {
            return try FrozenContext(operationID: context.operationID, scope: context.scope, configurationRevision: .init(rawValue: 2),
                generations: context.generations, deadline: context.deadline, interactionPolicy: context.interactionPolicy)
        }
        return context
    }

    func retain(_ file: ProtectedFileReference, revision: StoreRevision, operation: OperationIdentity,
                deadline: MonotonicDeadline) async throws -> ArtifactLease {
        calls.append("retain")
        XCTAssertEqual(file, fixture.file)
        XCTAssertEqual(revision, fixture.revision)
        XCTAssertEqual(operation, fixture.operation)
        let original = try await fixture.owner.retainOriginal(.init(artifactID: fixture.artifact.id,
            byteCount: fixture.artifact.byteCount, operation: operation, scope: file.scope, generations: file.generations, deadline: deadline))
        let lease = try XCTUnwrap(original)
        borrowed = lease
        return lease.lease
    }

    func inspect(_ lease: ArtifactLease, format: PackageFormat) async throws -> CacheItemExportAndSharing.Readback {
        calls.append("inspect")
        XCTAssertEqual(lease, borrowed?.lease)
        let bytes = try await fixture.read()
        let archivePolicy = try ArchivePolicy()
        let checked = try bytes.withUnsafeBytes { try ZIPArchivePreflight(bytes: $0, policy: archivePolicy, checkpoint: {}).scan() }
        let archive = try Archive(data: bytes, accessMode: .read)
        var members: [CacheItemExportAndSharing.Member] = []
        var directoryContents = Data()
        for entry in archive {
            var contents = Data()
            let crc = try archive.extract(entry) { contents.append($0) }
            XCTAssertEqual(crc, entry.checksum)
            directoryContents.append(contents)
            let classification: CacheItemExportAndSharing.Member.Classification =
                entry.path.hasSuffix("/opaque.data") ? (fixture.content == .key ? .privateKey : .unclassified) : .applicationPayload
            members.append(.init(path: entry.path, classification: classification))
        }
        if fault == .incomplete { _ = members.popLast() }
        let output = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: format == .ipa ? bytes : directoryContents)))
        digest = output
        if fault == .cancelAfterInspect { withUnsafeCurrentTask { $0?.cancel() } }
        let observedDigest = fault == .wrongDigest ? try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 9, count: 32)) : output
        return .init(lease: lease, format: fault == .otherFormat ? .applicationBundleArchive : format,
            deliveredDigest: observedDigest,
            entryCount: UInt64(checked.count), members: members)
    }

    func handoff(_ lease: ArtifactLease, policy: ArtifactExportPolicy, effect: EffectID) throws -> EffectReceipt {
        calls.append("handoff")
        XCTAssertEqual(lease, borrowed?.lease)
        XCTAssertEqual(policy.recipientID, fixture.recipient)
        admittedPolicy = policy
        let digest = try XCTUnwrap(digest)
        return EffectReceipt(operationID: lease.operation.operationID, effectID: fault == .wrongEffect ? EffectID(UUID()) : effect,
            scope: lease.scope, generations: lease.generations, subjectIDs: [.artifact(lease.artifact.id)],
            recordedAt: Date(timeIntervalSince1970: 80), certainty: fault == .partial ? .partial : .confirmed,
            evidence: .init(level: .independentlyObserved, actualDigest: digest))
    }

    func release(_ lease: ArtifactLease) async {
        calls.append("release")
        XCTAssertEqual(lease, borrowed?.lease)
        await drain()
    }

    func drain() async {
        if let original = borrowed {
            borrowed = nil
            await fixture.owner.releaseOriginal(original)
        }
    }
}

private final class SharingBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    func set(_ value: Data) { lock.withLock { bytes = value } }
    func data() -> Data { lock.withLock { bytes } }
}
