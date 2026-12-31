@_spi(PrivateStore) import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

#if BST_SIGN_EXPORT_PERSISTENCE_TEST
@testable import ByStoreInfrastructure
#endif

final class BSTART0023Tests: XCTestCase {
    func testExactRepeatedRequestReplaysOnlyCommittedEventsAndBindsTerminalBytes() async throws {
        let run = try ExportFixture()
        let owner = run.coordinator()
        let handle = try await owner.submitExport(run.request, idempotencyKey: run.key)
        let terminal = try await terminalEvents(from: owner, handle: handle)
        XCTAssertEqual(terminal.last?.terminalSnapshot?.state, .succeeded)
        XCTAssertEqual(terminal.last?.terminalSnapshot?.completion?.outcomeDigest, run.packaged.id.digest.digest)
        XCTAssertEqual(terminal.map(\.committedRevision.rawValue), Array(1...UInt64(terminal.count)))

        let reopened = run.coordinator()
        let repeated = try await reopened.submitExport(run.request, idempotencyKey: run.key)
        XCTAssertEqual(repeated.operationID, handle.operationID)
        XCTAssertEqual(repeated.cursor, terminal.last?.committedRevision)
        let tail = try await terminalEvents(from: reopened, handle: repeated)
        XCTAssertTrue(tail.isEmpty)
        let suffix = try await terminalEvents(from: reopened, handle: .init(operationID: handle.operationID,
                                                                            cursor: terminal[1].committedRevision))
        XCTAssertEqual(suffix, Array(terminal.dropFirst(2)))
        let retargeted = try run.request(changes: [], recipient: UUID())
        do {
            _ = try await reopened.submitExport(retargeted, idempotencyKey: run.key)
            XCTFail("Changing the immutable recipient must conflict with the committed request")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .conflictingIdentity)
            XCTAssertFalse(String(describing: failure).contains(run.operation.operationID.rawValue.uuidString))
        }
        let changedContents = try run.request(changes: [.setDisplayName(target: run.path, value: "private-name")])
        do {
            _ = try await reopened.submitExport(changedContents, idempotencyKey: run.key)
            XCTFail("A reused customization digest cannot hide a changed request")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .conflictingIdentity)
        }
        let actions = await run.recorder.actions
        XCTAssertEqual(actions, [.original, .stage, .customize, .sign, .verify, .package, .retire, .handoff])
    }

    func testCancellationDrainsTheOriginalSignerBeforeStageRetirementAndPreventsHandoff() async throws {
        let run = try ExportFixture(mode: .suspendedSigner)
        let owner = run.coordinator()
        let handle = try await owner.submitExport(run.request, idempotencyKey: run.key)
        await run.recorder.signingEntered()
        let cancel = try await owner.cancel(handle.operationID)
        XCTAssertEqual(cancel, .awaitingUninterruptibleCall)
        let cancelling = try await owner.snapshot(handle.operationID)
        XCTAssertEqual(cancelling.state, .cancelling)
        let held = await run.recorder.actions
        XCTAssertEqual(held, [.original, .stage, .customize, .sign])
        await run.recorder.releaseSigner()

        let result = try await terminalEvents(from: owner, handle: handle)
        XCTAssertEqual(result.last?.terminalSnapshot?.state, .cancelled)
        let finished = await run.recorder.actions
        XCTAssertEqual(finished, held + [.retire])
        let repeated = try await owner.cancel(handle.operationID)
        XCTAssertEqual(repeated, .alreadyTerminal)
    }

    func testWrongIndependentVerificationRefusesPackagingAndRetiresOnlyItsStage() async throws {
        let run = try ExportFixture(mode: .wrongVerification)
        let owner = run.coordinator()
        let handle = try await owner.submitExport(run.request, idempotencyKey: run.key)
        let result = try await terminalEvents(from: owner, handle: handle)
        XCTAssertEqual(result.last?.terminalSnapshot?.state, .failed)
        XCTAssertEqual(result.last?.terminalSnapshot?.failure?.code, .integrityFailure)
        let actions = await run.recorder.actions
        XCTAssertEqual(actions, [.original, .stage, .customize, .sign, .verify, .retire])
    }

    func testObserverDetachAndUnacknowledgedHandoffLeaveAnObserveOnlyRecoveryProposal() async throws {
        let run = try ExportFixture(mode: .lostHandoff)
        let owner = run.coordinator()
        let handle = try await owner.submitExport(run.request, idempotencyKey: run.key)
        let observer = try await owner.events(handle.operationID, after: handle.cursor)
        let consumed = expectation(description: "Detached UI received a committed event")
        let subscriber = Task {
            for try await _ in observer {
                consumed.fulfill()
                break
            }
        }
        await fulfillment(of: [consumed], timeout: 10)
        _ = try await subscriber.value
        await run.recorder.handoffEntered()
        let whileObserved = try await owner.snapshot(handle.operationID)
        XCTAssertEqual(whileObserved.state, .running)
        XCTAssertEqual(whileObserved.effects.onlyElement?.status, .submitted)
        await run.recorder.releaseHandoff()

        let recovered = expectation(description: "Uncertain effect entered recovery")
        let watch = try await owner.events(handle.operationID, after: whileObserved.revision)
        let recoveryObserver = Task {
            for try await event in watch {
                if case .transition(to: .recoveryRequired, evidence: _) = event.event.payload {
                    recovered.fulfill()
                    break
                }
            }
        }
        await fulfillment(of: [recovered], timeout: 10)
        _ = try await recoveryObserver.value
        let reopened = run.coordinator()
        let proposal = try await reopened.reconcile(handle.operationID)
        XCTAssertEqual(proposal.action, .reconcileEffects)
        XCTAssertEqual(proposal.effectIDs, Set(whileObserved.effects.map(\.intent.effectID)))
        XCTAssertEqual(proposal.attemptID, whileObserved.attemptID)
        let coalesced = try await reopened.submitExport(run.request, idempotencyKey: run.key)
        XCTAssertEqual(coalesced.operationID, handle.operationID)
        let actions = await run.recorder.actions
        XCTAssertEqual(actions.filter { $0 == .handoff }.count, 1)
    }

    func testInterruptedStageIsRetiredAndRecreatedFromTheOriginalAfterDurableReadback() async throws {
        let run = try ExportFixture(mode: .suspendedSigner)
        let first = run.coordinator()
        let handle = try await first.submitExport(run.request, idempotencyKey: run.key)
        await run.recorder.signingEntered()
        // The journal is restored with the old process' stage metadata but its dispatcher
        // does not yield a verified package. Simulate the startup state transition.
        try await run.journal.markInterrupted()
        await run.recorder.releaseSigner()
        await run.recorder.originalReleased()
        let second = run.coordinator()
        let proposal = try await second.reconcile(handle.operationID)
        let authorization = try RecoveryAuthorization(id: UUID(), plan: proposal, expiresAt: proposal.expiresAt,
                                                      authorizedAt: ExportFixtureClock().now())
        let restarted = try await second.recoverInterruptedExport(run.request, proposal: proposal, authorization: authorization)
        let result = try await terminalEvents(from: second, handle: restarted)
        XCTAssertEqual(result.last?.terminalSnapshot?.state, .succeeded)
        let actions = await run.recorder.actions
        XCTAssertEqual(actions.filter { $0 == .stage }.count, 2)
        XCTAssertEqual(actions.filter { $0 == .handoff }.count, 1)
        XCTAssertEqual(actions[4], .original)
        XCTAssertEqual(actions[5], .discardInterruptedStage)
    }

    func testStaleSignerCallbackCannotBecomeACommittedExport() async throws {
        let run = try ExportFixture(mode: .suspendedSigner)
        let owner = run.coordinator()
        let handle = try await owner.submitExport(run.request, idempotencyKey: run.key)
        await run.recorder.signingEntered()
        await run.recorder.invalidateContext()
        await run.recorder.releaseSigner()
        let result = try await terminalEvents(from: owner, handle: handle)
        XCTAssertEqual(result.last?.terminalSnapshot?.failure?.code, .staleGeneration)
        let actions = await run.recorder.actions
        XCTAssertEqual(actions, [.original, .stage, .customize, .sign, .retire])
    }

    func testScopeInvalidatedDuringFinalJournalReadNeverDispatchesHandoff() async throws {
        let run = try ExportFixture()
        let owner = run.coordinator(journalOverride: { command, owner, metadata in
            let receipt = try await run.journal.apply(command, owner: owner, metadata: metadata)
            if case .snapshot(let current) = receipt.outcome,
               current.effects.onlyElement?.status == .submitted {
                await run.recorder.invalidateContext()
            }
            return receipt
        })
        let handle = try await owner.submitExport(run.request, idempotencyKey: run.key)
        await run.recorder.originalReleased()

        let result = try await owner.snapshot(handle.operationID)
        XCTAssertEqual(result.state, .recoveryRequired)
        XCTAssertEqual(result.effects.onlyElement?.status, .submitted)
        let actions = await run.recorder.actions
        XCTAssertEqual(actions, [.original, .stage, .customize, .sign, .verify, .package, .retire])
    }

    func testCancellationDuringFinalScopeRevalidationNeverDispatchesHandoff() async throws {
        let run = try ExportFixture(mode: .suspendedHandoffAdmission)
        let owner = run.coordinator()
        let handle = try await owner.submitExport(run.request, idempotencyKey: run.key)
        await run.recorder.handoffAdmissionEntered()
        let cancel = try await owner.cancel(handle.operationID)
        XCTAssertEqual(cancel, .awaitingUninterruptibleCall)
        await run.recorder.releaseHandoff()
        await run.recorder.originalReleased()

        let result = try await owner.snapshot(handle.operationID)
        XCTAssertEqual(result.state, .recoveryRequired)
        XCTAssertEqual(result.effects.onlyElement?.status, .submitted)
        let actions = await run.recorder.actions
        XCTAssertFalse(actions.contains(.handoff))
    }

    #if BST_SIGN_EXPORT_PERSISTENCE_TEST
    func testM17LegacyWriterRejectsRecoveryMetadataBeforeAdmission() async throws {
        let fixture = try ExportFixture()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("m08-export-legacy-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let schema = try StoreSchema(id: .init(rawValue: UUID()), version: 1, minimumReadableVersion: 1)
        let store = PrivateStore(rootURL: root, installationID: fixture.scope.installationID,
                                 clock: ExportFixtureClock())
        let journal = OperationJournalStore(store: store, schema: schema)
        let plan = try OperationPlan(kind: .signExport, context: fixture.request.signingPlan.context,
            requestID: fixture.key, version: .init(revision: 1, digest: fixture.signed.id.digest.digest),
            deadline: fixture.deadline)
        let initial = try OperationSnapshot(plan: plan, attemptID: fixture.operation.attemptID)
        let command = JournalCommand.admit(plan: plan, initialSnapshot: initial)
        let metadata = try JournalRecoveryMetadata(operationResources: .resourceFree)
        do {
            _ = try await journal.journal(command, owner: .artifacts, recovery: metadata)
            XCTFail("Legacy V1 admitted a recovery binding that its reader cannot reopen")
            return
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        let legacy = try await journal.journal(command, owner: .artifacts)
        XCTAssertEqual(legacy.outcome, .admitted(initial))
        XCTAssertEqual(legacy.revision.value, 1)
        try await store.close()
        let reopened = PrivateStore(rootURL: root, installationID: fixture.scope.installationID,
                                    clock: ExportFixtureClock())
        let read = try await OperationJournalStore(store: reopened, schema: schema)
            .journal(.read(plan.operationID, scope: fixture.scope, generations: fixture.generations, after: .init(rawValue: 0)),
                     owner: .artifacts)
        XCTAssertEqual(read.outcome, .snapshot(initial))
        try await reopened.close()
    }

    func testM17JournalReopensTheExactM08OutcomeAndReplayCursor() async throws {
        let fixture = try ExportFixture()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("m08-export-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.artifactWriterSchemaVersion,
                                     minimumReadableVersion: 1)
        func owner(_ store: PrivateStore) -> SigningExportCoordinator {
            let journal = OperationJournalStore(store: store, schema: schema)
            let outbox = CommittedEventOutbox(journal: journal)
            return fixture.coordinator(journalOverride: { command, owner, metadata in
                if let metadata { return try await journal.journal(command, owner: owner, recovery: metadata) }
                return try await journal.journal(command, owner: owner)
            }, eventsOverride: { snapshot, cursor in
                try await outbox.events(for: .init(operationID: snapshot.operationID, owner: .artifacts,
                    scope: snapshot.scope, generations: snapshot.generations, after: cursor))
            })
        }
        let first = PrivateStore(rootURL: root, installationID: fixture.scope.installationID,
                                 clock: ExportFixtureClock(), journalWallTime: { fixture.wallTime })
        guard case .ready = try await first.open(schema) else { return XCTFail("Initial protected store must open") }
        let coordinator = owner(first)
        let operation: OperationHandle
        do {
            operation = try await coordinator.submitExport(fixture.request, idempotencyKey: fixture.key)
        } catch {
            XCTFail("Exact M08 plan admission failed: \(error)")
            return
        }
        let initialEvents: [CommittedOperationEvent]
        do {
            initialEvents = try await terminalEvents(from: coordinator, handle: operation)
        } catch {
            XCTFail("Initial committed M08 event replay failed: \(error)")
            return
        }
        let terminal = try XCTUnwrap(initialEvents.last?.terminalSnapshot)
        XCTAssertEqual(terminal.state, .succeeded)
        XCTAssertEqual(terminal.completion?.outcomeDigest, fixture.packaged.id.digest.digest)
        try await first.close()
        let reopened = PrivateStore(rootURL: root, installationID: fixture.scope.installationID,
                                    clock: ExportFixtureClock(), journalWallTime: { fixture.wallTime })
        let readiness = try await reopened.open(schema)
        guard case .ready = readiness else { return XCTFail("M17 did not reopen the committed M08 journal: \(readiness)") }
        let resumed = owner(reopened)
        let restored = try await resumed.snapshot(operation.operationID)
        XCTAssertEqual(restored, terminal)
        let replayed = try await terminalEvents(from: resumed, handle: operation)
        XCTAssertEqual(replayed, initialEvents)
        let repeated = try await resumed.submitExport(fixture.request, idempotencyKey: fixture.key)
        XCTAssertEqual(repeated.cursor, terminal.revision)
        let actions = await fixture.recorder.actions
        XCTAssertEqual(actions.filter { $0 == .handoff }.count, 1)
        try await reopened.close()
    }
    #endif

    private func terminalEvents(from coordinator: SigningExportCoordinator, handle: OperationHandle) async throws
        -> [CommittedOperationEvent] {
        let stream = try await coordinator.events(handle.operationID, after: handle.cursor)
        let drained = expectation(description: "Committed event stream ends at a terminal cursor")
        let observer = Task {
            defer { drained.fulfill() }
            var result: [CommittedOperationEvent] = []
            for try await event in stream { result.append(event) }
            return result
        }
        await fulfillment(of: [drained], timeout: 10)
        observer.cancel()
        return try await observer.value
    }
}

private struct ExportFixture: Sendable {
    enum Mode: Sendable { case ordinary, suspendedSigner, wrongVerification, lostHandoff, suspendedHandoffAdmission }

    let scope: Scope
    let generations: ContextGenerations
    let key = RequestID(UUID())
    let operation: OperationIdentity
    let request: SigningExportRequest
    let path: BundleRelativePath
    let manifest: BundleManifest
    let signed: ArtifactRef
    let packaged: ArtifactRef
    let verification: VerificationPolicy
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20_000_000_000))
    let wallTime = Date(timeIntervalSince1970: 1_800_000_000)
    let root = UUID()
    let journal: ExportJournalFixture
    let recorder: ExportRecorder
    let mode: Mode

    init(mode: Mode = .ordinary) throws {
        self.mode = mode
        recorder = ExportRecorder()
        let account = AccountID(UUID())
        let team = AppleTeamID("SYNTHETIC01")
        let accountTeam = AccountTeamKey(accountID: account, appleTeamID: team)
        scope = try Scope(installationID: InstallationID(UUID()), accountID: account, teamID: team)
        generations = .init(account: .init(rawValue: 1), session: .init(rawValue: 2), team: .init(rawValue: 3))
        operation = .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: key)
        let profileDigest = ProfilePlanDigest(digest: try Self.digest(1))
        let artifactDigest = ArtifactPlanDigest(digest: try Self.digest(2))
        let context = try FrozenContext(operationID: operation.operationID, scope: scope,
            configurationRevision: .init(rawValue: 1), generations: generations,
            deadline: .init(instant: wallTime.addingTimeInterval(60)), interactionPolicy: .foreground,
            planDigests: .init(artifact: artifactDigest, profile: profileDigest))
        journal = ExportJournalFixture(scope: scope, generations: generations)
        path = try BundleRelativePath(rawValue: "Payload/Fixture.app")
        let original = try Self.artifact(3)
        signed = try Self.artifact(4)
        packaged = try Self.artifact(5)
        let bundleID = OriginalBundleID("com.example.fixture")
        manifest = try BundleManifest(id: XCTUnwrap(original.manifestID), artifactID: original.id, revision: 1,
            originalMainBundleID: bundleID, targets: [
                ManifestTarget(path: path, kind: .mainApplication, originalBundleID: bundleID,
                  executablePath: .init(rawValue: "Payload/Fixture.app/Fixture"), executableDigest: Self.digest(6),
                  infoPlistDigest: Self.digest(7), byteCount: 128)
            ], platform: ReleasePlatformID("iOS"), minimumOSVersion: "15.0", expandedByteCount: 256)
        let certificate = CertificateID(digest: try Self.digest(8))
        let profileID = ProfileID(digest: try Self.digest(9))
        let profile = try ProvisioningProfile(profileID: profileID, profileUUID: UUID(), accountTeam: accountTeam,
            bundlePattern: .exact(EffectiveBundleID(bundleID.rawValue)), createdAt: wallTime.addingTimeInterval(-30),
            expiresAt: wallTime.addingTimeInterval(3600), certificateIDs: [certificate], deviceIdentifiers: [],
            appGroups: [], capabilities: [], entitlements: .init(entries: []), signatureTrust: .cryptographicallyVerified,
            trustEvidence: .init(profileID: profileID, evidenceLevel: .cryptographicallyVerified, verifiedAt: wallTime))
        let teamScope = try AccountTeamScope(scope: scope, generations: generations)
        let proofID = EffectID(UUID())
        let proof = try Self.digest(10)
        let subject: [EvidenceSubjectID] = [.profile(profileID)]
        let evidence = RedactedEvidence(level: .independentlyObserved, expectedDigest: proof, actualDigest: proof)
        let confirmation = try ProvisioningReceipt(operation: operation, scope: teamScope, outcome: .confirmed,
            certainty: .confirmed, recovery: .none, intents: [
                .init(operationID: operation.operationID, effectID: proofID, attemptID: operation.attemptID,
                    planVersion: .init(revision: 1, digest: proof), kind: .profileMutation, scope: scope,
                    generations: generations, subjectIDs: subject, desiredDigest: proof, deadline: deadline, requiresObservation: true)
            ], effects: [
                .init(operationID: operation.operationID, effectID: proofID, scope: scope, generations: generations,
                      subjectIDs: subject, recordedAt: wallTime, certainty: .confirmed, evidence: evidence)
            ], observations: [
                .init(id: .init(UUID()), operationID: operation.operationID, effectID: proofID, scope: scope,
                      generations: generations, subjectIDs: subject, observedAt: wallTime, evidence: evidence)
            ])
        let profiles = try ProfileSet(scope: teamScope, operation: operation, planRevision: profileDigest, revision: 1,
            assignments: [.init(targetPath: path, profile: profile)], receipt: confirmation)
        let identity = try IdentitySelection(identityID: .init(UUID()), signingKey: .init(
            certificateID: certificate, keyID: .init(UUID()), publicKeyFingerprint: .init(digest: Self.digest(11)),
            accountTeam: accountTeam), keyOwner: .team(accountTeam),
            keyGenerations: .init(account: generations.account, team: generations.team),
            policy: .init(use: .localSigning, requiresTrustedIssuer: true, requiresPositiveRevocationEvidence: false,
                          maximumRevocationEvidenceAgeSeconds: nil))
        let customization = try CustomizationPlan(operation: operation, manifest: manifest, revision: 1,
                                                  digest: .init(digest: Self.digest(12)), changes: [])
        let signing = try SigningPlan(operation: operation, context: context, originalArtifact: original,
            manifest: manifest, artifactPlanDigest: artifactDigest, profileSet: profiles, identitySelection: identity,
            customizationDigest: customization.digest, enginePolicyRevision: 1)
        request = try SigningExportRequest(originalArtifact: original, customizationPlan: customization, signingPlan: signing,
            exportPolicy: .init(recipientID: UUID(), destination: .documentPicker, format: .ipa, explicitConsent: true, deadline: deadline))
        verification = try VerificationPolicy(revision: 1)
    }

    func request(changes: [CustomizationChange], recipient: UUID? = nil) throws -> SigningExportRequest {
        try SigningExportRequest(originalArtifact: request.originalArtifact, customizationPlan: .init(operation: operation,
            manifest: manifest, revision: 1, digest: request.customizationPlan.digest, changes: changes),
            signingPlan: request.signingPlan, exportPolicy: .init(recipientID: recipient ?? request.exportPolicy.recipientID,
                destination: request.exportPolicy.destination, format: request.exportPolicy.format,
                explicitConsent: request.exportPolicy.explicitConsent, deadline: deadline))
    }

    func coordinator(journalOverride: PerJobStagingAndCleanup.Journal? = nil,
                     eventsOverride: SigningExportCoordinator.CommittedEvents? = nil) -> SigningExportCoordinator {
        let pipeline = SigningExportCoordinator.Pipeline(openOriginal: { request in
            await recorder.record(.original)
            return try .init(lease: lease(request.originalArtifact), resource: resource(request.originalArtifact), manifest: manifest)
        }, stage: { original, _ in
            await recorder.record(.stage)
            let id = UUID()
            let lease = try StageLease(id: id, source: original.lease.artifact, manifest: original.manifest,
                operation: operation, context: request.signingPlan.context, deadline: deadline, stageRevision: 1,
                issuedAt: ExportFixtureClock().now())
            let file = try ProtectedFileReference(id: id, rootID: root, owner: .artifacts, operation: operation,
                scope: scope, generations: generations, digest: original.lease.artifact.id.digest.digest,
                byteCount: original.lease.artifact.byteCount, revision: 1)
            return try .init(lease: lease, resource: .init(partition: partition(), reference: .file(file))) { before, retained in
                XCTAssertEqual(before.phase, .cleaning)
                XCTAssertEqual(retained.first?.key, original.resource.key)
                await recorder.record(.retire)
            }
        }, customize: { plan, stage in
            await recorder.record(.customize)
            return try PreparedBundle(plan: plan, stage: stage, outputManifest: manifest, stageRevision: 2)
        }, sign: { plan, _, _ in
            await recorder.record(.sign)
            if mode == .suspendedSigner { await recorder.waitForSignerRelease() }
            return try SigningArtifact(
                id: .init(recordID: .init(UUID()), contentDigest: .init(digest: signed.id.digest.digest)),
                artifact: signed, plan: plan)
        }, verify: { artifact, policy in
            await recorder.record(.verify)
            return try report(mode == .wrongVerification ? request.originalArtifact : artifact, policy: policy)
        }, package: { result, _, policy in
            await recorder.record(.package)
            XCTAssertTrue(result.isLocallyVerified)
            return try .init(lease: lease(packaged), resource: resource(packaged), report: report(packaged, policy: policy),
                             signedInput: result.artifact.id, format: request.exportPolicy.format)
        }, handoff: { output, policy, effect in
            await recorder.record(.handoff)
            XCTAssertEqual(policy.recipientID, request.exportPolicy.recipientID)
            if mode == .lostHandoff {
                await recorder.waitForHandoffRelease()
                throw CocoaError(.fileWriteUnknown)
            }
            return .init(operationID: operation.operationID, effectID: effect, scope: scope, generations: generations,
                subjectIDs: [.artifact(output.lease.artifact.id)], recordedAt: wallTime, certainty: .confirmed,
                evidence: .init(level: .independentlyObserved, actualDigest: output.lease.artifact.id.digest.digest))
        }, release: { lease in
            if lease.artifact == request.originalArtifact { await recorder.recordOriginalReleased() }
        })
        return SigningExportCoordinator(scope: scope, generations: generations, clock: ExportFixtureClock(),
            wallTime: { wallTime }, verification: verification, current: { supplied in
                XCTAssertEqual(supplied, operation)
                if mode == .suspendedHandoffAdmission,
                   await journal.latest?.effects.onlyElement?.status == .submitted {
                    await recorder.record(.handoffAdmission)
                    await recorder.waitForHandoffRelease()
                }
                if await recorder.contextInvalidated {
                    throw Failure(classification: .init(domain: .artifact, code: .staleGeneration, phase: .signed,
                        retry: .never, effectCertainty: .unavailable, recoveryAction: .none), operationID: operation.operationID,
                        attemptID: operation.attemptID, scope: scope)
                }
                return request.signingPlan.context
            }, pipeline: pipeline, journal: journalOverride ?? { command, owner, metadata in
                try await journal.apply(command, owner: owner, metadata: metadata)
            }, events: eventsOverride ?? { snapshot, cursor in await journal.events(snapshot, cursor: cursor) },
            recoverStage: { proposal, approval, original in
                XCTAssertEqual(proposal.id, approval.planID)
                XCTAssertEqual(original.key.id, request.originalArtifact.storageReferenceID)
                await recorder.record(.discardInterruptedStage)
            })
    }

    private static func digest(_ value: UInt8) throws -> SHA256Digest { try .init(bytes: Data(repeating: value, count: 32)) }

    private static func artifact(_ value: UInt8) throws -> ArtifactRef {
        try .init(id: .init(digest: .init(digest: digest(value)), kind: .init("ipa")), byteCount: 256,
                  manifestID: .init(digest: digest(value + 40)), storageReferenceID: UUID())
    }

    private func lease(_ artifact: ArtifactRef) throws -> ArtifactLease {
        try .init(id: UUID(), artifact: artifact, operation: operation, scope: scope, generations: generations, deadline: deadline, issuedAt: ExportFixtureClock().now())
    }

    private func partition() throws -> RecoveryPartition { try .init(family: .artifactFiles, scope: scope, storage: .files(rootID: root)) }

    private func resource(_ artifact: ArtifactRef) throws -> RecoveryResource {
        let file = try ProtectedFileReference(id: artifact.storageReferenceID, rootID: root, owner: .artifacts,
            operation: operation, scope: scope, generations: generations, digest: artifact.id.digest.digest,
            byteCount: artifact.byteCount, revision: 2)
        return try .init(partition: partition(), reference: .file(file))
    }

    private func report(_ artifact: ArtifactRef, policy: VerificationPolicy) throws -> VerificationReport {
        try VerificationReport(artifact: artifact, policy: policy, findings: policy.requiredDimensions.map { dimension in
            try VerificationFinding(dimension: dimension, status: .passed, evidence: .init(
                level: [.codeDirectory, .cms, .requirements].contains(dimension) ? .cryptographicallyVerified : .independentlyObserved))
        })
    }
}

private struct ExportFixtureClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 100) }
}

private actor ExportJournalFixture {
    let scope: Scope
    let generations: ContextGenerations
    let schema = StoreSchemaID(rawValue: UUID())
    var latest: OperationSnapshot?
    var records: [CommittedOperationEvent] = []
    var subscribers: [UUID: AsyncThrowingStream<CommittedOperationEvent, Error>.Continuation] = [:]
    var revision: UInt64 = 0

    init(scope: Scope, generations: ContextGenerations) {
        self.scope = scope
        self.generations = generations
    }

    func apply(_ command: JournalCommand, owner: OperationOwner, metadata: JournalRecoveryMetadata?) throws -> JournalReceipt {
        try command.validate(owner: owner, at: ExportFixtureClock().now())
        try metadata?.validate(command: command, owner: owner)
        let outcome: JournalReceipt.Outcome
        switch command {
        case .admit(_, let initial):
            XCTAssertNotNil(metadata)
            if let latest {
                outcome = .duplicate(latest)
            } else {
                latest = initial
                outcome = .admitted(initial)
            }
        case .transition(let before, let event, let after):
            guard latest == before else { throw failure(.staleGeneration) }
            let committed = try CommittedOperationEvent(before: before, event: event, committedSnapshot: after)
            publish(committed, after: after)
            outcome = .transitioned(committed)
        case .commitOutcome(let event, let installed):
            XCTAssertNil(installed)
            guard let before = latest, before.revision == event.event.expectedRevision,
                  let after = event.terminalSnapshot else { throw failure(.staleGeneration) }
            publish(event, after: after)
            outcome = .outcomeCommitted(event, installedState: nil)
        case .read(let id, let scope, let generations, _):
            guard let latest, latest.operationID == id else { throw failure(.invalidInput) }
            guard latest.scope == scope, latest.generations == generations else { throw failure(.staleGeneration) }
            outcome = .snapshot(latest)
        case .saveRecoveryProposal(let plan):
            guard latest?.revision == plan.committedRevision else { throw failure(.staleGeneration) }
            outcome = .recoveryStored(plan)
        default:
            throw failure(.userRejected)
        }
        revision += 1
        return try .init(command: command, owner: owner, revision: .init(schemaID: schema, schemaVersion: 1,
            scope: scope, generations: generations, value: revision), outcome: outcome)
    }

    func events(_ snapshot: OperationSnapshot, cursor: EventSequence) -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<CommittedOperationEvent, Error>.makeStream()
        for event in records where event.committedRevision.rawValue > cursor.rawValue { continuation.yield(event) }
        if latest?.state.isTerminal == true {
            continuation.finish()
        } else {
            let id = UUID()
            subscribers[id] = continuation
            continuation.onTermination = { _ in Task { await self.remove(id) } }
        }
        return stream
    }

    func markInterrupted() throws {
        let before = try XCTUnwrap(latest)
        let event = OperationEvent(operationID: before.operationID, attemptID: before.attemptID, expectedRevision: before.revision,
                                   payload: .transition(to: .interrupted, evidence: .processRestarted))
        let after = try OperationReducer().reduce(before, event)
        publish(try .init(before: before, event: event, committedSnapshot: after), after: after)
    }

    private func remove(_ id: UUID) { subscribers.removeValue(forKey: id) }

    private func publish(_ event: CommittedOperationEvent, after: OperationSnapshot) {
        latest = after
        records.append(event)
        for continuation in subscribers.values {
            continuation.yield(event)
            if after.state.isTerminal { continuation.finish() }
        }
        if after.state.isTerminal { subscribers.removeAll() }
    }

    private func failure(_ code: FailureCode) -> Failure {
        Failure(classification: .init(domain: .persistence, code: code, phase: .committing, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none), scope: scope)
    }
}

private actor ExportRecorder {
    enum Action: Sendable, Equatable { case original, stage, customize, sign, verify, package, retire, handoff, handoffAdmission, discardInterruptedStage }
    private(set) var actions: [Action] = []
    private(set) var contextInvalidated = false

    func invalidateContext() { contextInvalidated = true }
    private var signerWaiters: [CheckedContinuation<Void, Never>] = []
    private var handoffWaiters: [CheckedContinuation<Void, Never>] = []
    private var originalWaiters: [CheckedContinuation<Void, Never>] = []
    private var signerGate: [CheckedContinuation<Void, Never>] = []
    private var handoffGate: [CheckedContinuation<Void, Never>] = []
    private var signerReleased = false
    private var handoffReleased = false
    private var originalIsReleased = false

    func record(_ action: Action) {
        actions.append(action)
        if action == .sign {
            signerWaiters.forEach { $0.resume() }
            signerWaiters.removeAll()
        }
        if action == .handoff || action == .handoffAdmission {
            handoffWaiters.forEach { $0.resume() }
            handoffWaiters.removeAll()
        }
    }

    func signingEntered() async {
        if actions.contains(.sign) { return }
        await withCheckedContinuation { signerWaiters.append($0) }
    }

    func handoffEntered() async {
        if actions.contains(.handoff) { return }
        await withCheckedContinuation { handoffWaiters.append($0) }
    }

    func handoffAdmissionEntered() async {
        if actions.contains(.handoffAdmission) { return }
        await withCheckedContinuation { handoffWaiters.append($0) }
    }

    func originalReleased() async {
        if originalIsReleased { return }
        await withCheckedContinuation { originalWaiters.append($0) }
    }

    func recordOriginalReleased() {
        originalIsReleased = true
        originalWaiters.forEach { $0.resume() }
        originalWaiters.removeAll()
    }

    func waitForSignerRelease() async {
        if signerReleased { return }
        await withCheckedContinuation { signerGate.append($0) }
    }

    func waitForHandoffRelease() async {
        if handoffReleased { return }
        await withCheckedContinuation { handoffGate.append($0) }
    }

    func releaseSigner() {
        signerReleased = true
        signerGate.forEach { $0.resume() }
        signerGate.removeAll()
    }

    func releaseHandoff() {
        handoffReleased = true
        handoffGate.forEach { $0.resume() }
        handoffGate.removeAll()
    }
}

private extension Array {
    var onlyElement: Element? { count == 1 ? first : nil }
}
