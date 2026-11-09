import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTART0022Tests: XCTestCase {
    func testAcquisitionFreezesInputAndRequiresScopedHTTPConsent() throws {
        let fixture = try Fixture()
        let policy = try AcquisitionPolicy(maximumCompressedBytes: 4_000, maximumRedirects: 2)
        let input = try fixture.acquisition(
            source: .remote(URL(string: "https://downloads.example.test/app.ipa?token=private")!)
        )
        try input.validate(
            policy: policy,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            at: fixture.now
        )
        XCTAssertFalse(String(describing: input).contains("private"))
        XCTAssertFalse(String(reflecting: input).contains("private"))
        XCTAssertFalse(AcquisitionSpec.self is any Codable.Type)

        let local = try fixture.acquisition(source: .localSelection(Fixture.uuid(91)))
        try local.validate(
            policy: policy,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            at: fixture.now
        )

        let consent = try HTTPOriginConsent(
            id: Fixture.uuid(92),
            origin: URL(string: "http://mirror.example.test:80/")!,
            scope: fixture.scope,
            generations: fixture.generations,
            consentedAt: fixture.wallNow
        )
        let httpPolicy = try AcquisitionPolicy(httpOriginConsent: consent)
        let httpInput = try fixture.acquisition(
            source: .remote(URL(string: "http://mirror.example.test/app.ipa")!)
        )
        try httpInput.validate(
            policy: httpPolicy,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            at: fixture.now
        )
        let wrongOrigin = try fixture.acquisition(
            source: .remote(URL(string: "http://other.example.test/app.ipa")!)
        )
        XCTAssertThrowsError(try wrongOrigin.validate(
            policy: httpPolicy,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }
    }

    func testAcquisitionRejectsMalformedBoundsStaleContextExpiryAndCancellation() async throws {
        let fixture = try Fixture()
        XCTAssertThrowsError(try fixture.acquisition(
            source: .remote(URL(string: "file:///tmp/app.ipa")!)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.acquisition(
            source: .remote(URL(string: "https://user:password@example.test/app.ipa")!)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.acquisition(
            source: .localSelection(Fixture.uuid(93)),
            expectedByteCount: ArchivePolicy.maximumCompressedInputBytes + 1
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try AcquisitionPolicy(maximumRedirects: 6)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let spec = try fixture.acquisition(source: .localSelection(Fixture.uuid(94)))
        let stale = OperationIdentity(
            operationID: fixture.operation.operationID,
            attemptID: AttemptID(rawValue: Fixture.uuid(95))
        )
        XCTAssertThrowsError(try spec.validate(
            policy: AcquisitionPolicy(),
            operation: stale,
            scope: fixture.scope,
            generations: fixture.generations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try spec.validate(
            policy: AcquisitionPolicy(),
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            at: MonotonicInstant(uptimeNanoseconds: 900)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }

        let cancelled = Task {
            try spec.validate(
                policy: AcquisitionPolicy(),
                operation: fixture.operation,
                scope: fixture.scope,
                generations: fixture.generations,
                at: fixture.now
            )
        }
        cancelled.cancel()
        do {
            try await cancelled.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
            XCTAssertEqual((error as? Failure)?.effectCertainty, .cancelled)
        }
    }

    func testArchivePolicyCannotExceedAcceptedResourceCeilings() throws {
        let strict = try ArchivePolicy(
            compressedInputBytes: 10_000,
            singleEntryExpandedBytes: 20_000,
            totalExpandedBytes: 30_000,
            entryCount: 100,
            pathUTF8Bytes: 100,
            pathDepth: 12,
            expansionRatio: 20,
            processingNanoseconds: 5_000_000_000,
            streamingBufferBytes: 1_024
        )
        XCTAssertEqual(strict.compressedInputBytes, 10_000)
        XCTAssertEqual(strict.streamingBufferBytes, 1_024)
        XCTAssertEqual(try ArchivePolicy().entryCount, ArchivePolicy.maximumEntries)
        XCTAssertThrowsError(try ArchivePolicy(totalExpandedBytes: ArchivePolicy.maximumExpandedBytes + 1)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try ArchivePolicy(streamingBufferBytes: 0)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testManifestCapturesImmutableTargetsAndRejectsAmbiguousGraph() throws {
        let fixture = try Fixture()
        let artifact = try fixture.artifact(digestByte: 10, manifestByte: 11)
        let manifest = try fixture.manifest(for: artifact, manifestByte: 11, includeExtension: true)
        XCTAssertEqual(manifest.targets.count, 2)
        XCTAssertEqual(manifest.targets.first(where: { $0.kind == .mainApplication })?.originalBundleID?.rawValue,
                       "com.example.synthetic")
        XCTAssertEqual(manifest.artifactID, artifact.id)

        let main = try fixture.mainTarget(path: "Payload/Sample.app")
        let collidingMain = try fixture.mainTarget(path: "Payload/sample.app")
        XCTAssertThrowsError(try BundleManifest(
            id: fixture.manifestID(12),
            artifactID: artifact.id,
            revision: 1,
            originalMainBundleID: OriginalBundleID("com.example.synthetic"),
            targets: [main, collidingMain],
            platform: ReleasePlatformID("iOS"),
            expandedByteCount: 4_000
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let extensionWithoutParent = try fixture.extensionTarget(
            path: "Payload/Missing.app/PlugIns/Widget.appex",
            parent: "Payload/Missing.app"
        )
        XCTAssertThrowsError(try BundleManifest(
            id: fixture.manifestID(13),
            artifactID: artifact.id,
            revision: 1,
            originalMainBundleID: OriginalBundleID("com.example.synthetic"),
            targets: [main, extensionWithoutParent],
            platform: ReleasePlatformID("iOS"),
            expandedByteCount: 4_000
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try BundleRelativePath(rawValue: "Payload/../outside.app")) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testCustomizationUsesExclusiveStageAndProducesNewManifestRevision() throws {
        let fixture = try Fixture()
        let source = try fixture.artifact(digestByte: 20, manifestByte: 21)
        let sourceManifest = try fixture.manifest(for: source, manifestByte: 21, includeExtension: true)
        let stage = try fixture.stage(source: source, manifest: sourceManifest)
        let extPath = try BundleRelativePath(rawValue: "Payload/Sample.app/PlugIns/Widget.appex")
        let plan = try CustomizationPlan(
            operation: fixture.operation,
            manifest: sourceManifest,
            revision: 1,
            digest: fixture.artifactPlanDigest(22),
            changes: [.removeExtension(extPath)]
        )
        let output = try fixture.artifact(digestByte: 23, manifestByte: 24)
        let outputManifest = try fixture.manifest(for: output, manifestByte: 24, includeExtension: false)
        let prepared = try PreparedBundle(
            plan: plan,
            stage: stage,
            outputManifest: outputManifest,
            stageRevision: 2
        )
        XCTAssertEqual(prepared.sourceArtifactID, source.id)
        XCTAssertEqual(prepared.resultingStage.source.id, source.id)
        XCTAssertEqual(prepared.resultingStage.manifestID, outputManifest.id)
        XCTAssertEqual(prepared.resultingStage.stageRevision, 2)
        XCTAssertEqual(prepared.resultingStage.appliedCustomizationDigest, plan.digest)

        let alternative = try CustomizationPlan(
            operation: fixture.operation,
            manifest: sourceManifest,
            revision: 2,
            digest: fixture.artifactPlanDigest(25),
            changes: [.replaceIcon(
                target: try BundleRelativePath(rawValue: "Payload/Sample.app"),
                contentDigest: fixture.digest(26)
            )]
        )
        XCTAssertNotEqual(plan.digest, alternative.digest)
    }

    func testArtifactLeaseAndStageRejectWrongOwnerGenerationAndExpiredDeadline() throws {
        let fixture = try Fixture()
        let artifact = try fixture.artifact(digestByte: 30, manifestByte: 31)
        let manifest = try fixture.manifest(for: artifact, manifestByte: 31)
        let lease = try ArtifactLease(
            id: Fixture.uuid(32),
            artifact: artifact,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            deadline: fixture.deadline,
            issuedAt: fixture.now
        )
        try lease.validate(
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            at: fixture.now
        )
        XCTAssertThrowsError(try lease.validate(
            operation: OperationIdentity(
                operationID: fixture.operation.operationID,
                attemptID: AttemptID(rawValue: Fixture.uuid(33))
            ),
            scope: fixture.scope,
            generations: fixture.generations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let stage = try fixture.stage(source: artifact, manifest: manifest)
        try stage.validate(operation: fixture.operation, context: fixture.context, at: fixture.now)
        XCTAssertThrowsError(try stage.validate(
            operation: fixture.operation,
            context: fixture.context,
            at: MonotonicInstant(uptimeNanoseconds: 900)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
    }

    func testVerificationPolicyKeepsMandatoryChecksAndReportRequiresEvidence() throws {
        let fixture = try Fixture()
        let artifact = try fixture.artifact(digestByte: 40, manifestByte: 41)
        XCTAssertThrowsError(try VerificationPolicy(revision: 1, requiredDimensions: [.structure])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let policy = try VerificationPolicy(revision: 2)
        let findings = try VerificationDimension.mandatoryLocal.map { dimension in
            try VerificationFinding(
                dimension: dimension,
                status: .passed,
                evidence: RedactedEvidence(
                    level: [.codeDirectory, .cms, .requirements].contains(dimension)
                        ? .cryptographicallyVerified : .independentlyObserved
                )
            )
        }
        let report = try VerificationReport(artifact: artifact, policy: policy, findings: findings)
        XCTAssertTrue(report.isLocallyVerified)
        XCTAssertFalse(report.hasFailure)

        let weakFindings = try findings.map { finding in
            try VerificationFinding(
                dimension: finding.dimension,
                status: .passed,
                evidence: RedactedEvidence(level: .serviceAcknowledged)
            )
        }
        let weakReport = try VerificationReport(artifact: artifact, policy: policy, findings: weakFindings)
        XCTAssertFalse(weakReport.isLocallyVerified)
        XCTAssertFalse(weakReport.satisfiesPolicy)
        let externalPolicy = try VerificationPolicy(
            revision: 3,
            requiredDimensions: VerificationDimension.mandatoryLocal.union([.externalTrust])
        )
        let externalFindings = findings + [
            try VerificationFinding(dimension: .externalTrust, status: .unavailable)
        ]
        let externalReport = try VerificationReport(
            artifact: artifact,
            policy: externalPolicy,
            findings: externalFindings
        )
        XCTAssertTrue(externalReport.isLocallyVerified)
        XCTAssertFalse(externalReport.satisfiesPolicy)
        XCTAssertThrowsError(try VerificationFinding(dimension: .cms, status: .passed)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testRecoveryProposalAndAuthorizationBindAttemptRevisionGenerationsAndExpiry() throws {
        let fixture = try Fixture()
        let snapshot = try fixture.snapshot(kind: .signExport, state: .recoveryRequired)
        let plan = try RecoveryPlan(
            id: Fixture.uuid(50),
            snapshot: snapshot,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            action: .startNewAttempt,
            expiresAt: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 800)),
            issuedAt: fixture.now
        )
        let userActionPlan = try RecoveryPlan(
            id: Fixture.uuid(57),
            snapshot: snapshot,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            action: .requireUserAction,
            expiresAt: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 800)),
            issuedAt: fixture.now
        )
        XCTAssertEqual(userActionPlan.action, .requireUserAction)
        let created = try fixture.snapshot(kind: .signExport, state: .created)
        XCTAssertThrowsError(try RecoveryPlan(
            id: Fixture.uuid(58),
            snapshot: created,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            action: .requireUserAction,
            expiresAt: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 800)),
            issuedAt: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let authorization = try RecoveryAuthorization(
            id: Fixture.uuid(51),
            plan: plan,
            expiresAt: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 700)),
            authorizedAt: fixture.now
        )
        try authorization.validate(
            plan: plan,
            snapshot: snapshot,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertFalse(String(describing: plan).contains(snapshot.operationID.rawValue.uuidString))
        XCTAssertFalse(String(reflecting: authorization).contains(snapshot.attemptID.rawValue.uuidString))

        let staleSnapshot = try fixture.snapshot(
            kind: .signExport,
            state: .recoveryRequired,
            revision: EventSequence(rawValue: snapshot.revision.rawValue + 1)
        )
        XCTAssertThrowsError(try authorization.validate(
            plan: plan,
            snapshot: staleSnapshot,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let wrongAttemptSnapshot = try fixture.snapshot(
            kind: .signExport,
            state: .recoveryRequired,
            attemptID: AttemptID(rawValue: Fixture.uuid(56))
        )
        XCTAssertThrowsError(try authorization.validate(
            plan: plan,
            snapshot: wrongAttemptSnapshot,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try RecoveryPlan(
            id: Fixture.uuid(52),
            snapshot: snapshot,
            currentScope: fixture.scope,
            currentGenerations: ContextGenerations(account: AccountGeneration(rawValue: 99)),
            action: .startNewAttempt,
            expiresAt: fixture.deadline,
            issuedAt: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try RecoveryPlan(
            id: Fixture.uuid(53),
            snapshot: snapshot,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            action: .startNewAttempt,
            expiresAt: fixture.deadline,
            issuedAt: MonotonicInstant(uptimeNanoseconds: fixture.deadline.instant.uptimeNanoseconds)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
    }

    func testRecoveryAttemptTransitionEnvelopePreservesValidatedAndCommittedAttempts() throws {
        let fixture = try Fixture()
        let before = try fixture.snapshot(kind: .signExport, state: .recoveryRequired)
        let nextAttempt = AttemptID(rawValue: Fixture.uuid(61))
        let event = OperationEvent(
            operationID: before.operationID,
            attemptID: before.attemptID,
            expectedRevision: before.revision,
            payload: .transition(
                to: .queued,
                evidence: .recoveryResolvedForNewAttempt(OperationRecoveryResumeEvidence(
                    attemptID: before.attemptID,
                    newAttemptID: nextAttempt,
                    planVersion: before.plan.version,
                    currentGenerations: before.generations,
                    at: fixture.now,
                    authorization: .startNewAttempt
                ))
            )
        )
        let committed = try OperationReducer().reduce(before, event)
        let envelope = try CommittedOperationEvent(
            before: before,
            event: event,
            committedSnapshot: committed
        )
        XCTAssertEqual(envelope.owner, .artifacts)
        XCTAssertEqual(envelope.validatedAttemptID, before.attemptID)
        XCTAssertEqual(envelope.attemptID, nextAttempt)
        XCTAssertEqual(envelope.committedRevision, committed.revision)
        XCTAssertEqual(envelope.generations, committed.generations)
        XCTAssertNil(envelope.terminalSnapshot)

        let forged = try fixture.snapshot(
            kind: .signExport,
            state: .queued,
            revision: committed.revision,
            attemptID: nextAttempt
        )
        XCTAssertThrowsError(try CommittedOperationEvent(
            before: before,
            event: event,
            committedSnapshot: forged
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invariantViolation)
        }
    }

    func testSyntheticOwnerRejectsDuplicateRecoveryAuthorizationConsumption() async throws {
        let fixture = try Fixture()
        let snapshot = try fixture.snapshot(kind: .install, state: .recoveryRequired)
        let plan = try RecoveryPlan(
            id: Fixture.uuid(54),
            snapshot: snapshot,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            action: .startNewAttempt,
            expiresAt: fixture.deadline,
            issuedAt: fixture.now
        )
        let authorization = try RecoveryAuthorization(
            id: Fixture.uuid(55),
            plan: plan,
            expiresAt: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 700)),
            authorizedAt: fixture.now
        )
        let owner = RecoveryConsumptionFake()
        try await owner.consume(authorization, plan: plan, snapshot: snapshot, fixture: fixture)
        do {
            try await owner.consume(authorization, plan: plan, snapshot: snapshot, fixture: fixture)
            XCTFail("Duplicate one-use recovery authorization must be rejected by the owner CAS.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .staleGeneration)
        }
    }

    func testCommittedTerminalSnapshotAndAllFourOwnerFakes() async throws {
        let fixture = try Fixture()
        let created = try fixture.snapshot(kind: .signExport, state: .created)
        let terminalEvent = OperationEvent(
            operationID: created.operationID,
            attemptID: created.attemptID,
            expectedRevision: created.revision,
            payload: .transition(to: .cancelled, evidence: .cancelledBeforeStart)
        )
        let terminal = try OperationReducer().reduce(created, terminalEvent)
        let terminalEnvelope = try CommittedOperationEvent(
            before: created,
            event: terminalEvent,
            committedSnapshot: terminal
        )
        XCTAssertEqual(terminalEnvelope.terminalSnapshot, terminal)
        XCTAssertTrue(terminalEnvelope.isTerminal)

        let mappings: [(OperationKind, OperationOwner)] = [
            (.signExport, .artifacts),
            (.install, .appManagement),
            (.backup, .backups),
            (.jit, .developerTools)
        ]
        let completeMapping: [(OperationKind, OperationOwner)] = [
            (.install, .appManagement), (.reinstall, .appManagement), (.update, .appManagement),
            (.selfUpdate, .appManagement), (.profileRefresh, .appManagement), (.fullResign, .appManagement),
            (.remove, .appManagement), (.signExport, .artifacts), (.backup, .backups),
            (.deactivate, .backups), (.activate, .backups), (.restore, .backups), (.jit, .developerTools)
        ]
        for (kind, owner) in completeMapping {
            XCTAssertEqual(OperationOwner.owner(for: kind), owner)
        }
        for (index, mapping) in mappings.enumerated() {
            let (kind, owner) = mapping
            let snapshot = try fixture.snapshot(kind: kind, state: .recoveryRequired)
            let plan = try RecoveryPlan(
                id: Fixture.uuid(UInt8(index + 100)),
                snapshot: snapshot,
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                action: .requireUserAction,
                expiresAt: fixture.deadline,
                issuedAt: fixture.now
            )
            let fake = OperationOwnerFake(owner: owner, current: snapshot, recovery: plan)
            XCTAssertEqual(OperationOwner.owner(for: kind), owner)
            let read = try await fake.snapshot(snapshot.operationID)
            XCTAssertEqual(read, snapshot)
            let disposition = try await fake.cancel(snapshot.operationID)
            XCTAssertEqual(disposition, .accepted)
            let proposal = try await fake.reconcile(snapshot.operationID)
            XCTAssertEqual(proposal, plan)
            let stream = try await fake.events(snapshot.operationID, after: snapshot.revision)
            var observed = 0
            for try await _ in stream { observed += 1 }
            XCTAssertEqual(observed, 0)
            do {
                _ = try await fake.events(
                    snapshot.operationID,
                    after: EventSequence(rawValue: snapshot.revision.rawValue + 1)
                )
                XCTFail("A cursor beyond the committed revision must be rejected.")
            } catch {
                XCTAssertEqual((error as? Failure)?.code, .invalidInput)
            }
        }
        XCTAssertThrowsError(try OperationOwner.backups.validate(owns: .signExport, operation: created)) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }
    }

    func testCancelledObservationStreamEndsWithRedactedTypedFailure() async throws {
        let fixture = try Fixture()
        let snapshot = try fixture.snapshot(kind: .signExport, state: .recoveryRequired)
        let plan = try RecoveryPlan(
            id: Fixture.uuid(110),
            snapshot: snapshot,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            action: .requireUserAction,
            expiresAt: fixture.deadline,
            issuedAt: fixture.now
        )
        let cancellation = Failure(classification: FailureClassification(
            domain: .cancellation,
            code: .cancelled,
            phase: .observing,
            retry: .newAttempt,
            effectCertainty: .cancelled,
            recoveryAction: .startNewAttempt
        ))
        let fake = OperationOwnerFake(
            owner: .artifacts,
            current: snapshot,
            recovery: plan,
            eventFailure: cancellation
        )
        let stream = try await fake.events(snapshot.operationID, after: snapshot.revision)
        do {
            for try await _ in stream {}
            XCTFail("Expected the cancelled stream to end with its typed failure.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
            XCTAssertEqual((error as? Failure)?.effectCertainty, .cancelled)
        }
        XCTAssertFalse(String(describing: cancellation).contains(snapshot.operationID.rawValue.uuidString))
    }

    func testCollectionRequestAndReportPreserveLastGoodAndDoNotOverstatePartialResults() throws {
        let fixture = try Fixture()
        let retained = try fixture.artifact(digestByte: 70, manifestByte: 71).id
        let candidate = try fixture.artifact(digestByte: 72, manifestByte: 73).id
        XCTAssertThrowsError(try CollectionRequest(
            scope: fixture.scope,
            expectedIndexRevision: 1,
            candidateIDs: [candidate],
            preserveIDs: [retained],
            maximumBytesToReclaim: 10_000
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let request = try CollectionRequest(
            scope: fixture.scope,
            expectedIndexRevision: 2,
            candidateIDs: [candidate, retained],
            preserveIDs: [retained],
            maximumBytesToReclaim: 1_000
        )
        let complete = try CollectionReport(
            request: request,
            indexRevision: 3,
            deleted: [CollectedArtifact(id: candidate, byteCount: 500)],
            retained: [RetainedArtifact(id: retained, reason: .lastGood)],
            certainty: .confirmed
        )
        XCTAssertEqual(complete.bytesReclaimed, 500)
        XCTAssertEqual(complete.retained.first?.reason, .lastGood)
        XCTAssertThrowsError(try CollectionReport(
            request: request,
            indexRevision: 3,
            deleted: [CollectedArtifact(id: candidate, byteCount: 500)],
            retained: [],
            certainty: .confirmed
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try CollectionReport(
            request: request,
            indexRevision: 3,
            deleted: [
                CollectedArtifact(id: candidate, byteCount: 500),
                CollectedArtifact(id: retained, byteCount: 100)
            ],
            retained: [],
            certainty: .confirmed
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testArtifactsPortHasExternalSyntheticConformerAndTypedFailureBoundary() async throws {
        let fixture = try Fixture()
        let input = try fixture.acquisition(source: .localSelection(Fixture.uuid(80)))
        let port: any ArtifactsPort = UnavailableArtifactsFake()
        XCTAssertFalse(ArtifactRef.self is any Codable.Type)
        XCTAssertFalse(CommittedOperationEvent.self is any Codable.Type)
        XCTAssertFalse(RecoveryAuthorization.self is any Codable.Type)
        do {
            _ = try await port.acquire(input, policy: AcquisitionPolicy())
            XCTFail("Expected synthetic adapter failure")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .unavailable)
            XCTAssertNil((error as? Failure)?.backendCode)
        }
    }

    func testSigningPlanBindsManifestProfilesProtectedIdentityStageAndExportConsent() throws {
        let fixture = try Fixture()
        let inspectedArtifact = try fixture.artifact(digestByte: 120, manifestByte: 121)
        let original = try ArtifactRef(
            id: inspectedArtifact.id,
            byteCount: inspectedArtifact.byteCount,
            storageReferenceID: inspectedArtifact.storageReferenceID
        )
        let manifest = try fixture.manifest(for: original, manifestByte: 121)
        let (profiles, selection, signingLease) = try fixture.signingInputs(for: manifest)
        let customization = try CustomizationPlan(
            operation: fixture.operation,
            manifest: manifest,
            revision: 1,
            digest: fixture.artifactPlanDigest(122),
            changes: []
        )
        let plan = try SigningPlan(
            operation: fixture.operation,
            context: fixture.context,
            originalArtifact: original,
            manifest: manifest,
            artifactPlanDigest: fixture.artifactPlanDigest(8),
            profileSet: profiles,
            identitySelection: selection,
            customizationDigest: customization.digest,
            enginePolicyRevision: 1
        )
        let stage = try fixture.stage(source: original, manifest: manifest)
        XCTAssertThrowsError(try plan.validate(stage: stage, identity: signingLease, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let prepared = try PreparedBundle(
            plan: customization,
            stage: stage,
            outputManifest: manifest,
            stageRevision: 2
        )
        try plan.validate(stage: prepared.resultingStage, identity: signingLease, at: fixture.now)
        XCTAssertEqual(plan.profileBindings.map(\.targetPath), [manifest.targets[0].path])

        let otherCustomization = try CustomizationPlan(
            operation: fixture.operation,
            manifest: manifest,
            revision: 2,
            digest: fixture.artifactPlanDigest(123),
            changes: []
        )
        let otherPrepared = try PreparedBundle(
            plan: otherCustomization,
            stage: stage,
            outputManifest: manifest,
            stageRevision: 2
        )
        XCTAssertThrowsError(try plan.validate(stage: otherPrepared.resultingStage, identity: signingLease, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let staleOperation = OperationIdentity(
            operationID: fixture.operation.operationID,
            attemptID: AttemptID(rawValue: Fixture.uuid(123))
        )
        let staleStage = try StageLease(
            id: Fixture.uuid(124),
            source: original,
            manifest: manifest,
            operation: staleOperation,
            context: fixture.context,
            deadline: fixture.deadline,
            stageRevision: 1,
            issuedAt: fixture.now
        )
        XCTAssertThrowsError(try plan.validate(stage: staleStage, identity: signingLease, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let exportPolicy = try ArtifactExportPolicy(
            recipientID: Fixture.uuid(125),
            destination: .shareBridge,
            format: .ipa,
            explicitConsent: true,
            deadline: fixture.deadline
        )
        try exportPolicy.validate(at: fixture.now)
        XCTAssertThrowsError(try exportPolicy.validate(
            at: MonotonicInstant(uptimeNanoseconds: fixture.deadline.instant.uptimeNanoseconds)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        let request = try SigningExportRequest(
            originalArtifact: original,
            customizationPlan: customization,
            signingPlan: plan,
            exportPolicy: exportPolicy
        )
        XCTAssertEqual(request.originalArtifact.id, original.id)
        XCTAssertFalse(String(describing: request).contains("Sample.app"))
        XCTAssertThrowsError(try ArtifactExportPolicy(
            recipientID: Fixture.uuid(126),
            destination: .documentPicker,
            format: .ipa,
            explicitConsent: false,
            deadline: fixture.deadline
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }

        let signedRef = try ArtifactRef(
            id: ArtifactID(
                digest: ArtifactContentDigest(digest: fixture.digest(127)),
                kind: ArtifactKindID("signed-ipa")
            ),
            byteCount: 2_000,
            manifestID: fixture.manifestID(128),
            storageReferenceID: Fixture.uuid(129)
        )
        let signed = try SigningArtifact(
            id: SigningArtifactID(
                recordID: SigningArtifactRecordID(rawValue: Fixture.uuid(130)),
                contentDigest: SigningArtifactContentDigest(digest: fixture.digest(127))
            ),
            artifact: signedRef,
            plan: plan
        )
        XCTAssertFalse(signed.isLocallyVerified)
        let findings = try VerificationDimension.mandatoryLocal.map { dimension in
            try VerificationFinding(
                dimension: dimension,
                status: .passed,
                evidence: RedactedEvidence(
                    level: [.codeDirectory, .cms, .requirements].contains(dimension)
                        ? .cryptographicallyVerified : .independentlyObserved
                )
            )
        }
        let report = try VerificationReport(
            artifact: signedRef,
            policy: VerificationPolicy(revision: 1),
            findings: findings
        )
        let verified = try signed.recording(report)
        XCTAssertTrue(verified.isLocallyVerified)
        XCTAssertThrowsError(try signed.recording(try VerificationReport(
            artifact: original,
            policy: VerificationPolicy(revision: 1),
            findings: findings
        ))) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }
}

private struct Fixture: Sendable {
    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (value, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }

    let installationID = InstallationID(rawValue: Self.uuid(1))
    let accountID = AccountID(rawValue: Self.uuid(2))
    let teamID = AppleTeamID(rawValue: "SYNTHETIC01")
    let operation = OperationIdentity(
        operationID: OperationID(rawValue: Self.uuid(3)),
        attemptID: AttemptID(rawValue: Self.uuid(4))
    )
    let accountGeneration = AccountGeneration(rawValue: 5)
    let sessionGeneration = SessionGeneration(rawValue: 6)
    let teamGeneration = TeamGeneration(rawValue: 7)
    let now = MonotonicInstant(uptimeNanoseconds: 100)
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 800))
    let wallNow = Date(timeIntervalSince1970: 1_800_000_000)
    let scope: Scope
    let generations: ContextGenerations
    let context: FrozenContext

    init() throws {
        let scope = try Scope(
            installationID: installationID,
            accountID: accountID,
            teamID: teamID
        )
        let generations = ContextGenerations(
            account: accountGeneration,
            session: sessionGeneration,
            team: teamGeneration
        )
        self.scope = scope
        self.generations = generations
        let artifactDigest = try SHA256Digest(hex: String(repeating: "08", count: 32))
        let profileDigest = try SHA256Digest(hex: String(repeating: "09", count: 32))
        let identityDigest = try SHA256Digest(hex: String(repeating: "0a", count: 32))
        context = try FrozenContext(
            operationID: operation.operationID,
            scope: scope,
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: generations,
            deadline: OperationDeadline(instant: wallNow.addingTimeInterval(300)),
            interactionPolicy: .foreground,
            planDigests: OperationPlanDigests(
                artifact: ArtifactPlanDigest(digest: artifactDigest),
                profile: ProfilePlanDigest(digest: profileDigest),
                identity: IdentityPlanDigest(digest: identityDigest)
            )
        )
    }

    func digest(_ value: UInt8) -> SHA256Digest {
        let component = String(format: "%02x", value)
        return try! SHA256Digest(hex: String(repeating: component, count: 32))
    }

    func artifactPlanDigest(_ value: UInt8) -> ArtifactPlanDigest {
        ArtifactPlanDigest(digest: digest(value))
    }

    func profilePlanDigest(_ value: UInt8) -> ProfilePlanDigest {
        ProfilePlanDigest(digest: digest(value))
    }

    func identityPlanDigest(_ value: UInt8) -> IdentityPlanDigest {
        IdentityPlanDigest(digest: digest(value))
    }

    func manifestID(_ value: UInt8) -> ManifestID { ManifestID(digest: digest(value)) }

    func artifact(digestByte: UInt8, manifestByte: UInt8) throws -> ArtifactRef {
        try ArtifactRef(
            id: ArtifactID(
                digest: ArtifactContentDigest(digest: digest(digestByte)),
                kind: ArtifactKindID("ipa")
            ),
            byteCount: 1_000,
            manifestID: manifestID(manifestByte),
            storageReferenceID: Self.uuid(digestByte &+ 80)
        )
    }

    func acquisition(
        source: AcquisitionSource,
        expectedByteCount: UInt64? = 1_000,
        deadline: MonotonicDeadline? = nil
    ) throws -> AcquisitionSpec {
        try AcquisitionSpec(
            download: DownloadIdentity(
                downloadID: DownloadID(rawValue: Self.uuid(12)),
                requestFingerprint: DownloadRequestFingerprint(digest: digest(13))
            ),
            operation: operation,
            scope: scope,
            generations: generations,
            source: source,
            expectedDigest: ArtifactContentDigest(digest: digest(14)),
            expectedByteCount: expectedByteCount,
            releaseID: ReleaseID(rawValue: Self.uuid(15)),
            deadline: deadline ?? self.deadline
        )
    }

    func mainTarget(path: String) throws -> ManifestTarget {
        try ManifestTarget(
            path: BundleRelativePath(rawValue: path),
            kind: .mainApplication,
            originalBundleID: OriginalBundleID("com.example.synthetic"),
            executablePath: BundleRelativePath(rawValue: path + "/Sample"),
            executableDigest: digest(16),
            infoPlistDigest: digest(17),
            entitlementsDigest: digest(18),
            resources: [
                ManifestResource(
                    path: BundleRelativePath(rawValue: path + "/Assets.car"),
                    digest: digest(19),
                    byteCount: 128
                )
            ],
            byteCount: 2_000
        )
    }

    func extensionTarget(path: String, parent: String) throws -> ManifestTarget {
        try ManifestTarget(
            path: BundleRelativePath(rawValue: path),
            kind: .appExtension,
            parentPath: BundleRelativePath(rawValue: parent),
            originalBundleID: OriginalBundleID("com.example.synthetic.widget"),
            executablePath: BundleRelativePath(rawValue: path + "/Widget"),
            executableDigest: digest(20),
            infoPlistDigest: digest(21),
            entitlementsDigest: digest(22),
            byteCount: 500
        )
    }

    func manifest(
        for artifact: ArtifactRef,
        manifestByte: UInt8,
        includeExtension: Bool = false
    ) throws -> BundleManifest {
        var targets = [try mainTarget(path: "Payload/Sample.app")]
        if includeExtension {
            targets.append(try extensionTarget(
                path: "Payload/Sample.app/PlugIns/Widget.appex",
                parent: "Payload/Sample.app"
            ))
        }
        return try BundleManifest(
            id: manifestID(manifestByte),
            artifactID: artifact.id,
            revision: 1,
            originalMainBundleID: OriginalBundleID("com.example.synthetic"),
            targets: targets,
            platform: ReleasePlatformID("iOS"),
            minimumOSVersion: "15.0",
            expandedByteCount: 4_000
        )
    }

    func stage(source: ArtifactRef, manifest: BundleManifest) throws -> StageLease {
        try StageLease(
            id: Self.uuid(30),
            source: source,
            manifest: manifest,
            operation: operation,
            context: context,
            deadline: deadline,
            stageRevision: 1,
            issuedAt: now
        )
    }

    func signingInputs(for manifest: BundleManifest) throws -> (ProfileSet, IdentitySelection, SigningLease) {
        let accountTeam = AccountTeamKey(accountID: accountID, appleTeamID: teamID)
        let teamScope = try AccountTeamScope(scope: scope, generations: generations)
        let profileID = ProfileID(digest: digest(40))
        let certificateID = CertificateID(digest: digest(41))
        let desiredDigest = digest(42)
        let effectID = EffectID(rawValue: Self.uuid(43))
        let planVersion = OperationPlanVersion(revision: 1, digest: digest(44))
        let subjects: [EvidenceSubjectID] = [.team(accountTeam), .profile(profileID)]
        let intent = OperationEffectIntent(
            operationID: operation.operationID,
            effectID: effectID,
            attemptID: operation.attemptID,
            planVersion: planVersion,
            kind: .profileMutation,
            scope: scope,
            generations: generations,
            subjectIDs: subjects,
            desiredDigest: desiredDigest,
            priorDigest: digest(45),
            deadline: deadline,
            requiresObservation: true
        )
        let receipt = EffectReceipt(
            operationID: operation.operationID,
            effectID: effectID,
            scope: scope,
            generations: generations,
            subjectIDs: subjects,
            recordedAt: wallNow,
            certainty: .confirmed,
            evidence: RedactedEvidence(
                level: .serviceAcknowledged,
                expectedDigest: desiredDigest,
                actualDigest: desiredDigest
            )
        )
        let observation = Observation(
            id: ObservationID(rawValue: Self.uuid(46)),
            operationID: operation.operationID,
            effectID: effectID,
            scope: scope,
            generations: generations,
            subjectIDs: subjects,
            observedAt: wallNow,
            evidence: RedactedEvidence(
                level: .independentlyObserved,
                expectedDigest: desiredDigest,
                actualDigest: desiredDigest
            )
        )
        let provisioningReceipt = try ProvisioningReceipt(
            operation: operation,
            scope: teamScope,
            outcome: .confirmed,
            certainty: .confirmed,
            recovery: .none,
            intents: [intent],
            effects: [receipt],
            observations: [observation]
        )
        let profileEvidence = try ProfileTrustEvidence(
            profileID: profileID,
            evidenceLevel: .cryptographicallyVerified,
            verifiedAt: wallNow
        )
        let profile = try ProvisioningProfile(
            profileID: profileID,
            profileUUID: Self.uuid(47),
            accountTeam: accountTeam,
            bundlePattern: .exact(EffectiveBundleID("com.example.synthetic")),
            createdAt: wallNow.addingTimeInterval(-100),
            expiresAt: wallNow.addingTimeInterval(10_000),
            certificateIDs: [certificateID],
            deviceIdentifiers: [],
            appGroups: [],
            capabilities: [],
            entitlements: try ProvisioningEntitlements(entries: []),
            signatureTrust: .cryptographicallyVerified,
            trustEvidence: profileEvidence
        )
        let targetPath = try BundleRelativePath(rawValue: "Payload/Sample.app")
        let profiles = try ProfileSet(
            scope: teamScope,
            operation: operation,
            planRevision: profilePlanDigest(9),
            revision: 1,
            assignments: [BundleProfileAssignment(targetPath: targetPath, profile: profile)],
            receipt: provisioningReceipt
        )
        let signingKey = SigningIdentityKey(
            certificateID: certificateID,
            keyID: KeyID(rawValue: Self.uuid(48)),
            publicKeyFingerprint: PublicKeyFingerprint(digest: digest(49)),
            accountTeam: accountTeam
        )
        let selection = try IdentitySelection(
            identityID: IdentityID(rawValue: Self.uuid(50)),
            signingKey: signingKey,
            keyOwner: .team(accountTeam),
            keyGenerations: ContextGenerations(account: accountGeneration, team: teamGeneration),
            policy: IdentityPolicy(
                use: .appleService,
                requiresTrustedIssuer: false,
                requiresPositiveRevocationEvidence: false,
                maximumRevocationEvidenceAgeSeconds: nil
            )
        )
        let keyScope = try Scope(
            installationID: installationID,
            accountID: accountID,
            teamID: teamID
        )
        let keyReference = SecretRef(
            id: Self.uuid(51),
            owner: .identities,
            purpose: .signingKey,
            scope: keyScope,
            generations: ContextGenerations(account: accountGeneration, team: teamGeneration),
            protectionClass: .signingKey
        )
        let lease = try SigningLease(
            selection: selection,
            keyReference: keyReference,
            operation: operation,
            context: context,
            deadline: deadline,
            issuedAt: now
        )
        XCTAssertEqual(manifest.targets.filter { $0.kind == .mainApplication }.count, 1)
        return (profiles, selection, lease)
    }

    func snapshot(
        kind: OperationKind,
        state: OperationState,
        revision: EventSequence = EventSequence(rawValue: 5),
        attemptID: AttemptID? = nil
    ) throws -> OperationSnapshot {
        let plan = try OperationPlan(
            kind: kind,
            context: context,
            requestID: RequestID(rawValue: Self.uuid(31)),
            version: OperationPlanVersion(revision: 1, digest: digest(32)),
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1_000))
        )
        let progress = try OperationProgress(
            completedUnits: 0,
            totalUnits: nil,
            sequence: EventSequence(rawValue: 0)
        )
        return OperationSnapshot(
            plan: plan,
            attemptID: attemptID ?? operation.attemptID,
            revision: revision,
            state: state,
            phase: state == .recoveryRequired ? .observing : nil,
            progress: progress,
            effects: [],
            cancellationRequested: false,
            failure: nil,
            completion: nil,
            waitingPrerequisite: nil,
            recoveryReason: state == .recoveryRequired ? .effectOutcomeUnknown : nil,
            executionMode: .normal,
            retryOf: nil
        )
    }
}

private struct OperationOwnerFake: OperationObservationPort {
    let owner: OperationOwner
    let current: OperationSnapshot
    let recovery: RecoveryPlan
    let eventFailure: Failure?

    init(owner: OperationOwner, current: OperationSnapshot, recovery: RecoveryPlan, eventFailure: Failure? = nil) {
        self.owner = owner
        self.current = current
        self.recovery = recovery
        self.eventFailure = eventFailure
    }

    func snapshot(_ id: OperationID) async throws -> OperationSnapshot {
        guard id == current.operationID else {
            throw Failure(classification: FailureClassification(
                domain: .authorization, code: .invalidInput, phase: .validating,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none
            ))
        }
        try owner.validate(owns: current.plan.kind, operation: current)
        return current
    }

    func events(_ id: OperationID, after: EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        _ = try await snapshot(id)
        guard after.rawValue <= current.revision.rawValue else {
            throw Failure(classification: FailureClassification(
                domain: .authorization, code: .invalidInput, phase: .observing,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none
            ))
        }
        if let eventFailure {
            return AsyncThrowingStream { $0.finish(throwing: eventFailure) }
        }
        return AsyncThrowingStream { $0.finish() }
    }

    func cancel(_ id: OperationID) async throws -> CancelDisposition {
        let value = try await snapshot(id)
        return value.state.isTerminal ? .alreadyTerminal : .accepted
    }

    func reconcile(_ id: OperationID) async throws -> RecoveryPlan {
        _ = try await snapshot(id)
        guard recovery.owner == owner else {
            throw Failure(classification: FailureClassification(
                domain: .authorization, code: .userRejected, phase: .validating,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none
            ))
        }
        return recovery
    }
}

private actor RecoveryConsumptionFake {
    private var consumed: Set<UUID> = []

    func consume(
        _ authorization: RecoveryAuthorization,
        plan: RecoveryPlan,
        snapshot: OperationSnapshot,
        fixture: Fixture
    ) throws {
        try authorization.validate(
            plan: plan,
            snapshot: snapshot,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        guard consumed.insert(authorization.id).inserted else {
            throw Failure(classification: FailureClassification(
                domain: .authorization,
                code: .staleGeneration,
                phase: .validating,
                retry: .newAttempt,
                effectCertainty: .unavailable,
                recoveryAction: .startNewAttempt
            ))
        }
    }
}

private struct UnavailableArtifactsFake: ArtifactsPort {
    private func unavailable(_ operation: OperationIdentity? = nil) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .artifact,
                code: .unavailable,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .chooseSupportedCapability
            ),
            operationID: operation?.operationID,
            attemptID: operation?.attemptID
        )
    }

    func snapshot(_ id: OperationID) async throws -> OperationSnapshot { throw unavailable() }
    func events(_ id: OperationID, after: EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        throw unavailable()
    }
    func cancel(_ id: OperationID) async throws -> CancelDisposition { throw unavailable() }
    func reconcile(_ id: OperationID) async throws -> RecoveryPlan { throw unavailable() }
    func submitExport(_ request: SigningExportRequest, idempotencyKey: RequestID) async throws -> OperationHandle {
        throw unavailable(request.signingPlan.operation)
    }
    func acquire(_ input: AcquisitionSpec, policy: AcquisitionPolicy) async throws -> ArtifactLease {
        throw unavailable(input.operation)
    }
    func inspect(_ artifact: ArtifactRef, policy: ArchivePolicy) async throws -> BundleManifest { throw unavailable() }
    func stage(_ artifact: ArtifactRef, operation: OperationID) async throws -> StageLease { throw unavailable() }
    func customize(_ plan: CustomizationPlan, stage: StageLease) async throws -> PreparedBundle {
        throw unavailable(plan.operation)
    }
    func sign(_ plan: SigningPlan, stage: StageLease, identity: SigningLease) async throws -> SigningArtifact {
        throw unavailable(plan.operation)
    }
    func verify(_ artifact: ArtifactRef, policy: VerificationPolicy) async throws -> VerificationReport {
        throw unavailable()
    }
    func package(_ signed: SigningArtifact, format: PackageFormat) async throws -> ArtifactLease {
        throw unavailable(signed.operation)
    }
    func release(_ lease: ArtifactLease) async {}
    func collect(_ request: CollectionRequest) async throws -> CollectionReport { throw unavailable() }
}
