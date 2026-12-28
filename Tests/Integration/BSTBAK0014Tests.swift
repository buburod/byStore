@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTBAK0014Tests: XCTestCase {
    func testBSTBZIPAndDirectoryRemainDistinctCandidatesForTheExactInstalledSlot() async throws {
        let f = try TransferFixture()
        defer { f.app.persistence.cleanup() }
        let formats: [(BackupImportExport.ImportFormat, BackupImportExport.Candidate.Provenance, BackupID?)] = [
            (.bstbV1(passphrase: f.secret(.backup)), .authenticatedBSTB, f.manifest.id),
            (.legacyZIP, .legacyZIP, nil),
            (try f.directory("selection-private-sentinel/retained.bak"), .legacyDirectory, nil)
        ]
        for (format, provenance, authentication) in formats {
            let workflow = f.workflow(read: { input, _ in
                .init(input: input, manifest: f.manifest, authenticatedBackupID: authentication)
            })
            let candidate = try await f.inspect(workflow, format: format, retained: f.manifest.id)
            XCTAssertEqual(candidate.provenance, provenance)
            XCTAssertEqual(candidate.manifest, f.manifest)
            XCTAssertEqual(candidate.input, f.input)
            XCTAssertEqual(candidate.selection, f.selection)
            // This import has a new attempt; the historic capture stays untouched.
            XCTAssertNotEqual(candidate.manifest.operation, candidate.input.operation)
            XCTAssertFalse(String(reflecting: candidate).contains("example.private.slot"))
        }
    }

    func testSiblingPrefixTraversalAndForeignDirectoryAuthorityNeverReachReader() async throws {
        let f = try TransferFixture()
        defer { f.app.persistence.cleanup() }
        let calls = TransferCalls()
        let workflow = f.workflow(read: { input, _ in
            await calls.read()
            return .init(input: input, manifest: f.manifest, authenticatedBackupID: nil)
        })
        await expect(.userRejected, f) {
            _ = try await f.inspect(workflow, format: f.directory("selection-private-sentinel-other/retained.bak"))
        }
        await expect(.staleGeneration, f) {
            _ = try await f.inspect(workflow, format: f.directory("selection-private-sentinel/retained.bak",
                                                               operation: f.manifest.operation))
        }
        for path in ["selection-private-sentinel/../outside", "/absolute/Private", "selection-private-sentinel\\other"] {
            XCTAssertThrowsError(try BackupRelativePath(rawValue: path)) { error in
                XCTAssertEqual((error as? Failure)?.code, .invalidInput)
                XCTAssertFalse(String(reflecting: error).contains(path))
            }
        }
        let reads = await calls.reads
        XCTAssertEqual(reads, 0)
    }

    func testStaleRetainedBackupAndMismatchedReadbackCannotReplaceLastGood() async throws {
        let f = try TransferFixture()
        defer { f.app.persistence.cleanup() }
        let mismatchedID = BackupID(recordID: f.manifest.id.recordID, manifestDigest: .init(digest: try f.app.digest(19)))
        await expect(.staleGeneration, f) {
            _ = try await f.inspect(f.workflow(), format: f.directory("selection-private-sentinel/retained.bak"),
                                    retained: mismatchedID)
        }
        let otherInput = try ArtifactLease(id: UUID(), artifact: f.input.artifact, operation: f.operation,
            scope: f.selection.scope, generations: f.selection.generations, deadline: f.selection.deadline,
            issuedAt: f.clock.now())
        await expect(.staleGeneration, f) {
            _ = try await f.inspect(f.workflow(read: { _, _ in
                .init(input: otherInput, manifest: f.manifest, authenticatedBackupID: nil)
            }), format: .legacyZIP)
        }
        XCTAssertEqual(f.manifest.id.manifestDigest.digest, f.manifest.integrityEvidence.actualDigest)
    }

    func testWrongScopeOrSecretAndFalseAuthenticationNeverProduceCandidate() async throws {
        let f = try TransferFixture()
        defer { f.app.persistence.cleanup() }
        let foreign = try TransferFixture()
        defer { foreign.app.persistence.cleanup() }
        let count = TransferCalls()
        let reader = f.workflow(read: { input, _ in
            await count.read()
            return .init(input: input, manifest: foreign.manifest, authenticatedBackupID: f.manifest.id)
        })
        await expect(.staleGeneration, f) {
            _ = try await f.inspect(reader, input: foreign.input, format: .legacyZIP)
        }
        await expect(.staleGeneration, f) {
            _ = try await f.inspect(reader, format: .bstbV1(passphrase: foreign.secret(.backup)))
        }
        let rejectedBeforeRead = await count.reads
        XCTAssertEqual(rejectedBeforeRead, 0)
        await expect(.staleGeneration, f) { _ = try await f.inspect(reader, format: .legacyZIP) }
        await expect(.integrityFailure, f) {
            _ = try await f.inspect(f.workflow(), format: .bstbV1(passphrase: f.secret(.backup)))
        }
        await expect(.integrityFailure, f) {
            _ = try await f.inspect(f.workflow(read: { input, _ in
                .init(input: input, manifest: f.manifest, authenticatedBackupID: f.manifest.id)
            }), format: .legacyZIP)
        }
    }

    func testCancellationDeadlineAndLostAuthorityPreventCandidateDelivery() async throws {
        let f = try TransferFixture()
        defer { f.app.persistence.cleanup() }
        let cancelled = await Task {
            let reader = f.workflow(read: { input, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return .init(input: input, manifest: f.manifest, authenticatedBackupID: nil)
            })
            do {
                _ = try await f.inspect(reader, format: .legacyZIP)
                return nil as Failure?
            } catch { return error as? Failure }
        }.value
        XCTAssertEqual(cancelled?.code, .cancelled)
        XCTAssertEqual(cancelled?.attemptID, f.operation.attemptID)
        let calls = TransferCalls()
        await expect(.staleGeneration, f) {
            let workflow = f.workflow(revalidate: { _, _, _ in
                if await calls.revalidated() > 1 { throw f.failure(.staleGeneration) }
            })
            _ = try await f.inspect(workflow, format: .legacyZIP)
        }
        await expect(.deadlineExceeded, f) {
            let workflow = f.workflow(read: { input, _ in
                f.clock.expire()
                return .init(input: input, manifest: f.manifest, authenticatedBackupID: nil)
            })
            _ = try await f.inspect(workflow, format: .legacyZIP)
        }
    }

    func testImportStorageAndUnknownCleanupPreserveTypedRecoveryWithoutAlternateRead() async throws {
        let f = try TransferFixture()
        defer { f.app.persistence.cleanup() }
        let calls = TransferCalls()
        for code in [FailureCode.persistenceFailure, .unknownOutcome] {
            await expect(code, f) {
                let workflow = f.workflow(read: { _, _ in
                    await calls.read()
                    throw f.failure(code)
                })
                _ = try await f.inspect(workflow, format: .bstbV1(passphrase: f.secret(.backup)))
            }
        }
        let reads = await calls.reads
        XCTAssertEqual(reads, 2)
    }

    func testEncryptedExportRequiresExactConsentAndReturnsOnlyBoundLease() async throws {
        let f = try TransferFixture()
        defer { f.app.persistence.cleanup() }
        let calls = TransferCalls()
        let handoff = UUID()
        let owner = f.workflow(revalidateExport: { _, _ in _ = await calls.revalidated() },
            stage: { manifest, authority, protection, id in
                await calls.read()
                guard manifest == f.manifest, authority.operation == f.operation else { throw f.failure(.staleGeneration) }
                return try f.lease(protection, handoff: id)
            })
        let authorization = try f.exportAuthority()
        await expect(.userRejected, f) {
            _ = try await owner.prepareExport(f.manifest, authorization: authorization,
                                              protection: f.protection(consent: false), handoffID: handoff)
        }
        await expect(.userRejected, f) {
            _ = try await owner.prepareExport(f.manifest, authorization: authorization,
                                              protection: f.protection(mode: .sanitized), handoffID: handoff)
        }
        let lease = try await owner.prepareExport(f.manifest, authorization: authorization,
                                                   protection: f.protection(), handoffID: handoff)
        XCTAssertEqual(lease.handoffID, handoff)
        XCTAssertEqual(lease.mode, .encrypted)
        XCTAssertEqual(lease.scope, f.selection.scope)
        let stages = await calls.reads
        let validations = await calls.validations
        XCTAssertEqual(stages, 1)
        XCTAssertEqual(validations, 2)
    }

    func testMismatchedExportHandoffAndAuthorityChangeAfterStageRequireReconciliation() async throws {
        let f = try TransferFixture()
        defer { f.app.persistence.cleanup() }
        let calls = TransferCalls()
        let authorization = try f.exportAuthority()
        let handoff = UUID()
        let owner = f.workflow(stage: { _, _, protection, _ in
            await calls.read()
            return try f.lease(protection, handoff: UUID())
        })
        await expect(.unknownOutcome, f) {
            _ = try await owner.prepareExport(f.manifest, authorization: authorization,
                                              protection: f.protection(), handoffID: handoff)
        }
        let lost = f.workflow(revalidateExport: { _, _ in
            if await calls.revalidated() > 1 { throw f.failure(.staleGeneration) }
        }, stage: { _, _, protection, handoff in
            await calls.read()
            return try f.lease(protection, handoff: handoff)
        })
        await expect(.unknownOutcome, f) {
            _ = try await lost.prepareExport(f.manifest, authorization: authorization,
                                             protection: f.protection(), handoffID: handoff)
        }
        let stages = await calls.reads
        XCTAssertEqual(stages, 2)
    }

    private func expect(_ code: FailureCode, _ fixture: TransferFixture, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected a scoped transfer failure", file: file, line: line)
        } catch {
            let typed = error as? Failure
            XCTAssertEqual(typed?.code, code, file: file, line: line)
            XCTAssertEqual(typed?.attemptID, fixture.operation.attemptID, file: file, line: line)
            XCTAssertEqual(typed?.scope, fixture.selection.scope, file: file, line: line)
            if code == .unknownOutcome {
                XCTAssertEqual(typed?.recoveryAction, .reconcileEffect, file: file, line: line)
            }
            for description in [String(describing: error), String(reflecting: error)] {
                XCTAssertFalse(description.contains("private-sentinel"), file: file, line: line)
                XCTAssertFalse(description.contains("FIXTURETEAM"), file: file, line: line)
                XCTAssertFalse(description.contains("example.private.slot"), file: file, line: line)
            }
        }
    }
}

private struct TransferFixture: Sendable {
    let app: InstalledRepositoryFixture
    let manifest: BackupManifest
    let target: InstalledApplicationExpectation
    let selection: SelectionContext
    let operation: OperationIdentity
    let input: ArtifactLease
    let clock = TransferClock()

    init() throws {
        let app = try InstalledRepositoryFixture()
        self.app = app
        let record = try app.record(1)
        target = try InstalledApplicationExpectation(installedApplicationID: record.installedApplicationID, key: record.key,
            revision: record.revision, originalMainBundleID: record.originalMainBundleID, signer: record.signer, extensionBundleIDs: [])
        let selection = try SelectionContext(scope: app.scope, selectedApplications: [.installed(id: app.installedID, key: app.key,
            revision: record.revision)], configurationRevision: .init(rawValue: 1), generations: app.generations,
            interactionPolicy: .foreground, deadline: app.deadline)
        self.selection = selection
        let digest = try app.digest(13)
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("ipa")), byteCount: 1,
                                       storageReferenceID: UUID())
        let helper = try BackupHelperIdentity(effectiveBundleID: .init("example.fixture.helper"), version: "1.0", artifact: artifact)
        let request = try BackupRequest(kind: .manual, target: record, originalPayload: artifact, helper: helper, roots: [.documents, .library])
        let capture = app.persistence.newOperation()
        let plan = try BackupPlan(request: request, selection: selection, operation: capture, planVersion: .init(revision: 1, digest: digest),
                                  reservedBackupRecordID: .init(UUID()), helperNonce: UUID(), expectedTransferRootID: UUID(), issuedAt: clock.now())
        let receipt = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("backup-manifest")),
                                       byteCount: 1, storageReferenceID: UUID())
        let response = HelperResponse(callbackID: UUID(), operation: capture, helperNonce: plan.helperNonce,
            backupID: .init(recordID: plan.reservedBackupRecordID, manifestDigest: .init(digest: digest)), scope: app.scope,
            generations: app.generations, manifestReceipt: receipt)
        manifest = try BackupManifest(plan: plan, receipt: plan.accept(response, at: clock.now()), capturedAt: app.date,
            operatingSystemVersion: "18.0", profileMappingRevision: 1, groupMappingRevision: 1,
            capturedRoots: request.roots, entries: [], completeness: .complete,
            integrityEvidence: .init(level: .cryptographicallyVerified, expectedDigest: digest, actualDigest: digest))
        let operation = app.persistence.newOperation()
        self.operation = operation
        input = try ArtifactLease(id: UUID(), artifact: artifact, operation: operation, scope: app.scope,
                                  generations: app.generations, deadline: app.deadline, issuedAt: clock.now())
    }

    func workflow(
        revalidate: @escaping @Sendable (OperationIdentity, SelectionContext, InstalledApplicationExpectation) async throws -> Void = { _, _, _ in },
        read: (@Sendable (ArtifactLease, BackupImportExport.ImportFormat) async throws -> BackupImportExport.Readback)? = nil,
        revalidateExport: @escaping @Sendable (BackupManifest, VaultScope) async throws -> Void = { _, _ in },
        stage: @escaping @Sendable (BackupManifest, VaultScope, ExportProtection, UUID) async throws -> ExportLease = { _, _, _, _ in
            throw CocoaError(.fileWriteUnknown)
        }
    ) -> BackupImportExport {
        .init(clock: clock, revalidateImport: revalidate, read: read ?? { input, _ in
            .init(input: input, manifest: manifest, authenticatedBackupID: nil)
        }, revalidateExport: revalidateExport, stageBSTB: stage)
    }

    func inspect(_ workflow: BackupImportExport, input: ArtifactLease? = nil, format: BackupImportExport.ImportFormat,
                 retained: BackupID? = nil) async throws -> BackupImportExport.Candidate {
        try await workflow.inspect(input ?? self.input, operation: operation, format: format,
                                   selection: selection, target: target, expectedRetainedBackup: retained)
    }

    func directory(_ path: String, operation: OperationIdentity? = nil) throws -> BackupImportExport.ImportFormat {
        .legacyDirectory(authorization: try FileScope(rootID: UUID(), owner: .backup, operation: operation ?? self.operation,
            scope: selection.scope, generations: selection.generations, allowedActions: [.read, .enumerate], deadline: selection.deadline),
            root: try BackupRelativePath(rawValue: "selection-private-sentinel"), selected: try BackupRelativePath(rawValue: path))
    }

    func secret(_ purpose: ProtectedValuePurpose) -> SecretInput {
        .init(id: UUID(), issuer: .appPresentation, intendedConsumer: .backup, purpose: purpose, operation: operation,
              scope: selection.scope, generations: selection.generations, deadline: selection.deadline)
    }

    func exportAuthority() throws -> VaultScope {
        try .init(owner: .backup, operation: operation, scope: selection.scope, generations: selection.generations,
                  allowedActions: [.export], allowedPurposes: [.backup], deadline: selection.deadline)
    }

    func protection(consent: Bool = true, mode: ExportProtection.Mode = .encrypted) -> ExportProtection {
        .init(owner: .backup, purpose: .backup, recipientID: UUID(), destination: .documentPicker,
              format: .backupArchive, mode: mode, explicitConsent: consent, requiresPassphrase: true,
              passphrase: secret(.exportPassphrase))
    }

    func lease(_ protection: ExportProtection, handoff: UUID) throws -> ExportLease {
        try .init(id: UUID(), stagedOutputID: UUID(), rootID: UUID(), handoffID: handoff, owner: .backup, protection: protection,
                  operation: operation, scope: selection.scope, generations: selection.generations, deadline: selection.deadline,
                  issuedAt: clock.now())
    }

    func failure(_ code: FailureCode) -> Failure {
        let unknown = code == .unknownOutcome
        return Failure(classification: .init(domain: .persistence, code: code, phase: .packaged,
            retry: unknown ? .afterReconciliation : .never, effectCertainty: unknown ? .unknown : .unavailable,
            recoveryAction: unknown ? .reconcileEffect : .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: selection.scope)
    }
}

private actor TransferCalls {
    private(set) var reads = 0
    private(set) var validations = 0

    func read() { reads += 1 }

    func revalidated() -> Int {
        validations += 1
        return validations
    }
}

private final class TransferClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 10

    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: time) } }
    func expire() { lock.withLock { time = 10_000_000_000 } }
}
