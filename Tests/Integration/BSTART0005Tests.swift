@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreSigningPrimitives
import CryptoKit
import Foundation
import XCTest
import ZIPFoundation

#if os(macOS)
@MainActor
final class BSTART0005Tests: XCTestCase {
    func testNestedChildrenAreSignedAndVerifiedBeforeAtomicPublication() async throws {
        let fixture = try await SigningTransactionFixture(nested: true)
        defer { fixture.remove() }
        let trace = SigningTrace()
        let result = try await fixture.sign(trace: trace)
        XCTAssertEqual(trace.paths(), ["Payload/Demo.app/Frameworks/Child.framework/Child", "Payload/Demo.app/Demo"])
        XCTAssertTrue(result.isLocallyVerified)
        XCTAssertEqual(result.parentArtifactID, fixture.source.lease.artifact.id)
        XCTAssertEqual(result.signingPlanDigest, fixture.plan.artifactPlanDigest)
        let stored = try await fixture.owner.historical(
            .artifactOwner(scope: fixture.stage.context.scope, generations: fixture.stage.context.generations, subject: .signed(result.id)),
            scope: fixture.stage.context.scope, generations: fixture.stage.context.generations, deadline: fixture.stage.deadline)
        guard case .artifactOwnership(let record)? = stored?.record,
              case .signed(let retained, _, let parent) = record.subject else {
            return XCTFail("No signed output was durably bound")
        }
        XCTAssertEqual(retained, result)
        XCTAssertEqual(parent.id, fixture.source.lease.artifact.storageReferenceID)
        XCTAssertEqual(record.file.revision, 2)
        let original = try await fixture.readOriginal()
        XCTAssertEqual(original, fixture.originalBytes)
    }

    func testAbsentOwnerInspectionBlocksTheDriverBeforeAnySigning() async throws {
        let fixture = try await SigningTransactionFixture(inspected: false)
        defer { fixture.remove() }
        let trace = SigningTrace()
        await assertFailure(.staleGeneration) { _ = try await fixture.sign(trace: trace) }
        XCTAssertEqual(trace.paths(), [])
        try await checkLastGood(fixture)
    }

    func testMissingOriginalResourcePreventsAnySigningOrPromotion() async throws {
        let fixture = try await SigningTransactionFixture(missingResource: true)
        defer { fixture.remove() }
        let trace = SigningTrace()
        await assertFailure(.integrityFailure) { _ = try await fixture.sign(trace: trace) }
        XCTAssertEqual(trace.paths(), [])
        try await checkLastGood(fixture)
    }

    func testEscapingArchiveLinkIsRejectedBeforeADriverCanBorrowTheStage() async throws {
        do {
            let fixture = try await SigningTransactionFixture(escapingLink: true)
            fixture.remove()
            XCTFail("An escaping alias must not produce an extracted stage")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
            XCTAssertFalse(String(reflecting: failure).contains("private-sentinel"))
        }
    }

    func testChangedSealsFailIndependentVerificationAndPreserveLastGood() async throws {
        let fixture = try await SigningTransactionFixture(nested: true)
        defer { fixture.remove() }
        let trace = SigningTrace()
        await assertFailure(.integrityFailure) { _ = try await fixture.sign(trace: trace, mismatchSeal: true) }
        XCTAssertEqual(trace.paths().count, 2)
        try await checkLastGood(fixture)
    }

    func testDriverFailureStopsBeforeTheParentAndKeepsPrimaryError() async throws {
        let fixture = try await SigningTransactionFixture(nested: true)
        defer { fixture.remove() }
        let trace = SigningTrace()
        let failure = Failure(classification: .init(domain: .artifact, code: .persistenceFailure, phase: .signed,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
        await assertFailure(.persistenceFailure) {
            _ = try await fixture.sign(trace: trace, failWith: failure)
        }
        XCTAssertEqual(trace.paths(), ["Payload/Demo.app/Frameworks/Child.framework/Child"])
        try await checkLastGood(fixture)
    }

    func testAbsentOrSubstitutedProfileFailsBeforeSigning() async throws {
        for supplied in [false, true] {
            let fixture = try await SigningTransactionFixture()
            defer { fixture.remove() }
            let trace = SigningTrace()
            await assertFailure(.integrityFailure) {
                _ = try await fixture.sign(trace: trace, substituteProfile: supplied, omitProfile: !supplied)
            }
            XCTAssertEqual(trace.paths(), [])
            try await checkLastGood(fixture)
        }
    }

    func testCancellationDrainsTheBorrowedDriverAndNeverSignsParent() async throws {
        let fixture = try await SigningTransactionFixture(nested: true)
        defer { fixture.remove() }
        let trace = SigningTrace()
        let admitted = AsyncStream<Void>.makeStream()
        let drain = DispatchSemaphore(value: 0)
        let task = Task {
            defer { admitted.continuation.finish() }
            return try await fixture.sign(trace: trace, beforeNative: {
                admitted.continuation.yield()
                admitted.continuation.finish()
                drain.wait()
            })
        }
        for await _ in admitted.stream { break }
        task.cancel()
        drain.signal()
        await assertFailure(.cancelled) { _ = try await task.value }
        XCTAssertEqual(trace.paths().count, 1)
        try await checkLastGood(fixture)
    }

    func testStaleOwnerObservationStopsBeforeWriting() async throws {
        let fixture = try await SigningTransactionFixture()
        defer { fixture.remove() }
        let trace = SigningTrace()
        let former = fixture.plan.context
        let changed = try FrozenContext(operationID: former.operationID, scope: former.scope, configurationRevision: .init(rawValue: 2),
                                       generations: former.generations, deadline: former.deadline, interactionPolicy: former.interactionPolicy,
                                       planDigests: former.planDigests)
        await assertFailure(.staleGeneration) { _ = try await fixture.sign(trace: trace, current: { _ in changed }) }
        XCTAssertEqual(trace.paths(), [])
        try await checkLastGood(fixture)
    }

    func testUnknownCommitRequiresReconciliationAndKeepsOriginalBytes() async throws {
        let fixture = try await SigningTransactionFixture(fault: .unknownBeforeSave)
        defer { fixture.remove() }
        let trace = SigningTrace()
        await assertFailure(.unknownOutcome) { _ = try await fixture.sign(trace: trace) }
        XCTAssertEqual(trace.paths().count, 1)
        try await checkLastGood(fixture)
    }

    private func checkLastGood(_ fixture: SigningTransactionFixture, file: StaticString = #filePath, line: UInt = #line) async throws {
        let revision = try await fixture.store.revision(for: fixture.stage.context.scope, generations: fixture.stage.context.generations)
        XCTAssertEqual(revision, fixture.expected, file: file, line: line)
        let original = try await fixture.readOriginal()
        XCTAssertEqual(original, fixture.originalBytes, file: file, line: line)
    }

    private func assertFailure(_ expected: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                               _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Expected failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expected, file: file, line: line)
            XCTAssertFalse(String(describing: failure).contains("private-sentinel"), file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-sentinel"), file: file, line: line)
        } catch {
            XCTFail("Expected typed signing failure", file: file, line: line)
        }
    }
}

private struct SigningTransactionFixture: Sendable {
    let source: OriginalPayloadLease
    let stage: StageLease
    let extracted: ConfinedArchiveStage
    let access: FileScope
    let files: ProtectedFileStore
    let sources: ArtifactAcquisitionSources
    let archives: ConfinedArchiveAdapter
    let owner: ArtifactsRepository
    let store: PrivateStore
    let expected: StoreRevision
    let plan: SigningPlan
    let identity: SigningLease
    let manifest: BundleManifest
    let app: BundleTarget
    let profile: Data
    let originalBytes: Data
    let engine: FixtureCMS
    let stageParent: URL
    let clock: ArtifactRepositoryClock
    private let fixtureRoot: URL

    init(nested: Bool = false, missingResource: Bool = false, escapingLink: Bool = false, inspected: Bool = true, fault: PrivateStoreFault = .none) async throws {
        let signed = try SignedVerificationFixture(nested: nested)
        defer { signed.remove() }
        let storage = try ArtifactRepositoryFixture(teamScoped: true)
        fixtureRoot = storage.root
        do {
            clock = storage.clock
            stageParent = storage.root.appendingPathComponent("isolated-signed-stages")
            let engineRoot = storage.root.appendingPathComponent("synthetic-engine")
            for path in [stageParent, engineRoot] {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            // The input fixture and the test driver share only this synthetic key pair.
            // Production signing receives a separately authorized M06 lease.
            for name in ["fixture-key.pem", "fixture-certificate.pem"] {
                try FileManager.default.copyItem(at: signed.root.appendingPathComponent(name), to: engineRoot.appendingPathComponent(name))
            }
            engine = FixtureCMS(existing: engineRoot, team: signed.team)
            let zip = try Archive(accessMode: .create)
            let main = try XCTUnwrap(signed.manifest.targets.first { $0.kind == .mainApplication })
            var targets: [ManifestTarget] = []
            for target in signed.manifest.targets {
                let folder = target.path.rawValue == main.path.rawValue ? "" : String(target.path.rawValue.dropFirst(main.path.rawValue.count + 1)) + "/"
                for name in ["Art.png", "_CodeSignature/CodeResources", "Info.plist", String(target.executablePath.rawValue.split(separator: "/").last!)] {
                    if missingResource && name == "Art.png" { continue }
                    let data = try Data(contentsOf: signed.url(folder + name))
                    try zip.addEntry(with: target.path.rawValue + "/" + name, type: .file, uncompressedSize: Int64(data.count)) {
                        offset, length in data.subdata(in: Int(offset)..<(Int(offset) + length))
                    }
                }
                let resource = try ManifestResource(path: .init(rawValue: target.path.rawValue + "/Art.png"),
                    digest: outputDigest(signed.resource), byteCount: UInt64(signed.resource.count))
                targets.append(try ManifestTarget(path: target.path, kind: target.kind, parentPath: target.parentPath,
                    originalBundleID: target.originalBundleID, executablePath: target.executablePath, executableDigest: target.executableDigest,
                    infoPlistDigest: target.infoPlistDigest, resources: [resource], byteCount: target.byteCount + resource.byteCount))
            }
            if escapingLink {
                let bytes = Data("../../../private-sentinel".utf8)
                try zip.addEntry(with: main.path.rawValue + "/Alias", type: .symlink, uncompressedSize: Int64(bytes.count)) {
                    _, _ in bytes
                }
            }

            originalBytes = try XCTUnwrap(zip.data)
            let content = try outputDigest(originalBytes)
            let manifestID = try artifactManifestID(kind: "ipa", digest: content)
            let artifact = try ArtifactRef(id: .init(digest: .init(digest: content), kind: .init("ipa")),
                byteCount: UInt64(originalBytes.count), manifestID: manifestID, storageReferenceID: UUID())
            manifest = try BundleManifest(id: manifestID, artifactID: artifact.id, revision: 1,
                originalMainBundleID: signed.manifest.originalMainBundleID, targets: targets,
                platform: .init("ios"), expandedByteCount: signed.manifest.expandedByteCount + 4_096)
            let operation = storage.newOperation()
            plan = try signed.signingPlan(storage: storage, operation: operation, source: artifact, manifest: manifest)
            let ref = SecretRef(id: UUID(), owner: .identities, purpose: .signingKey, scope: storage.scope,
                                generations: plan.identitySelection.keyGenerations, protectionClass: .signingKey)
            identity = try SigningLease(selection: plan.identitySelection, keyReference: ref, operation: operation,
                context: plan.context, deadline: storage.deadline, issuedAt: clock.now())
            stage = try StageLease(id: UUID(), source: artifact, manifest: manifest, operation: operation, context: plan.context,
                                   deadline: storage.deadline, stageRevision: 1, issuedAt: clock.now())
            app = try BundleTarget(path: main.path, kind: .application, originalBundleID: signed.manifest.originalMainBundleID,
                                   effectiveBundleID: .init(signed.identifier), entitlements: signed.entitlements)
            profile = signed.profile
            access = try FileScope(rootID: storage.rootID, owner: .artifacts, operation: operation, scope: storage.scope,
                generations: storage.generations, allowedActions: [.write, .rename, .read, .delete], deadline: storage.deadline)
            sources = ArtifactAcquisitionSources(other: OriginalSigningBytes(artifact: artifact, data: originalBytes, access: access))
            files = ProtectedFileStore(rootURL: storage.root.appendingPathComponent("per-operation-files"),
                installationID: storage.installation, sourceAccess: sources, clock: clock)
            archives = ConfinedArchiveAdapter(files: files, stageParent: stageParent, clock: clock)
            let privateStore = try await storage.open()
            let writer = ArtifactsRepository(store: privateStore, schema: storage.schema, files: files, rootID: storage.rootID, clock: clock)
            let pending = try ProtectedFileStage(id: artifact.storageReferenceID, source: .artifact(artifact), operation: operation,
                scope: storage.scope, generations: storage.generations, digest: content, byteCount: artifact.byteCount, deadline: storage.deadline)
            let candidate = try await files.files(.stage(pending), authorization: access)
            guard case .staged(let staged) = candidate.outcome else { throw CocoaError(.fileWriteUnknown) }
            let published = try await files.files(.promote(staged, expectedRevision: staged.revision), authorization: access)
            guard case .promoted(let retained) = published.outcome else { throw CocoaError(.fileWriteUnknown) }
            let request = try OriginalPayloadRequest(artifactID: artifact.id, byteCount: artifact.byteCount, operation: operation,
                scope: storage.scope, generations: storage.generations, deadline: storage.deadline)
            _ = try await writer.rememberOriginal(artifact, file: retained, request: request,
                                                  expected: storage.revision(privateStore), batchID: UUID())
            if inspected {
                let inspection = try ArtifactOwnershipRecord(subject: .inspected(manifest, parent: artifact), file: retained)
                _ = try await writer.publish(inspection, operation: operation, expected: storage.revision(privateStore),
                                             batchID: UUID(), deadline: storage.deadline)
            }
            if fault == .none {
                store = privateStore
                owner = writer
            } else {
                try await privateStore.close()
                store = try await storage.open(fault: fault)
                owner = ArtifactsRepository(store: store, schema: storage.schema, files: files, rootID: storage.rootID, clock: clock)
            }
            let leased = try await owner.retainOriginal(request)
            source = try XCTUnwrap(leased)
            expected = try await storage.revision(store)
            let read = try await files.files(.read(retained, leaseDeadline: storage.deadline), authorization: access)
            guard case .readLease(let file) = read.outcome else { throw CocoaError(.fileReadUnknown) }
            extracted = try await archives.extract(file, for: source.lease, authorization: access, policy: ArchivePolicy(),
                linkBoundary: main.path, executables: Set(targets.map(\.executablePath)))
        } catch {
            storage.cleanup()
            throw error
        }
    }

    func remove() { try? FileManager.default.removeItem(at: fixtureRoot) }

    func sign(
        trace: SigningTrace, mismatchSeal: Bool = false, failWith: Failure? = nil,
        substituteProfile: Bool = false, omitProfile: Bool = false, beforeNative: (@Sendable () -> Void)? = nil,
        current: IndependentSignatureVerifier.CurrentContext? = nil
    ) async throws -> SigningArtifact {
        let adapter = CodeSignKitAdapter(files: files, sources: sources, archives: archives, repository: owner,
            stageParent: stageParent, clock: clock, current: current ?? { _ in plan.context }) { target in
            trace.record(target.path.rawValue)
            beforeNative?()
            if let failWith { throw failWith }
            XCTAssertEqual(target.identity, identity)
            let reader = try MachOValidation(maximumBytes: 65_536, maximumRecords: 32)
            let prepared = try reader.prepareSigning(target.executable, signatureCapacities: [4_096])
            let slot = try XCTUnwrap(prepared.signatureSlots.first)
            let raw = Data(prepared.bytes.prefix(slot.lowerBound))
            let checkedInfo = try XCTUnwrap(target.info)
            let seal = try XCTUnwrap(target.resourceSeal)
            let result = try engine.executable(identifier: target.identifier, info: checkedInfo,
                seal: mismatchSeal ? seal + Data([0]) : seal, withEntitlements: !target.entitlements.entries.isEmpty,
                fileType: target.path.rawValue.hasSuffix(".framework/Child") ? 6 : 2, preparedPages: raw)
            return try prepared.assemble(signatures: [result.bytes.subdata(in: slot)])
        }
        let supplied: [BundleRelativePath: Data] = omitProfile ? [:] : [app.path: substituteProfile ? Data([8]) : profile]
        return try await adapter.sign(plan: plan, stage: stage, manifest: manifest, identity: identity,
            original: source, extracted: extracted, authorization: access, approvedTargets: [app], profiles: supplied,
            archive: ArchivePolicy(), verification: VerificationPolicy(revision: 1), expectedStoreRevision: expected)
    }

    func readOriginal() async throws -> Data {
        guard case .file(let retained) = source.resource.reference else { throw CocoaError(.fileReadUnknown) }
        let response = try await files.files(.read(retained, leaseDeadline: stage.deadline), authorization: access)
        guard case .readLease(let lease) = response.outcome else { throw CocoaError(.fileReadUnknown) }
        let capture = RecoveredSigningBytes()
        let body: @Sendable (UnsafeRawBufferPointer) -> Void = { capture.put(Data($0)) }
        try await files.withBorrowedFile(lease, authorization: access, using: body)
        return try XCTUnwrap(capture.get())
    }
}

private struct OriginalSigningBytes: ProtectedFileSourceAccess {
    let artifact: ArtifactRef
    let data: Data
    let access: FileScope

    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
        using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard source == .artifact(artifact), authorization == access else { throw CocoaError(.fileReadNoPermission) }
        try data.withUnsafeBytes(body)
    }
}

private final class SigningTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func record(_ path: String) { lock.withLock { values.append(path) } }
    func paths() -> [String] { lock.withLock { values } }
}

private final class RecoveredSigningBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data?
    func put(_ data: Data) { lock.withLock { bytes = data } }
    func get() -> Data? { lock.withLock { bytes } }
}

private func outputDigest(_ bytes: Data) throws -> ByStoreDomain.SHA256Digest {
    try .init(bytes: Data(SHA256.hash(data: bytes)))
}
#endif
