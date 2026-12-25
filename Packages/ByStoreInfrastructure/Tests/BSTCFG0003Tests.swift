import CoreData
import Foundation
import XCTest
import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTCFG0003Tests: XCTestCase {
    func testCancelledCommitIsRejectedBeforePersistence() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let initial = try await repository.snapshot(fixture.settingScope)
        let plan = try await repository.preview(
            fixture.draft(base: initial, value: "must-not-commit"),
            expectedRevision: initial.revision.rawValue
        )
        let gate = ConfigurationCommitGate()
        let commitTask = Task {
            await gate.waitUntilReleased()
            _ = try await repository.commit(plan)
        }

        await gate.waitUntilParked()
        commitTask.cancel()
        await gate.release()

        do {
            _ = try await commitTask.value
            XCTFail("A cancelled operation must not cross the durable mutation boundary.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }

        let current = try await repository.snapshot(fixture.settingScope)
        XCTAssertEqual(current, initial)
        try await store.close()
    }

    func testMissingGenerationAuthorityFailsClosedBeforeAnyCommit() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let repository = ConfigurationRepository(
            store: store,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: fixture.generations,
            clock: fixture.clock,
            generationFence: ConfigurationGenerationFenceCoordinator(
                initial: [:],
                clock: fixture.clock
            )
        )
        do {
            _ = try await repository.snapshot(fixture.settingScope)
            XCTFail("An unregistered generation authority must not be replaced by the frozen context.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        try await store.close()
    }

    func testCreateReadUpdateResetAndRestartPreserveScopedSnapshots() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let initial = try await repository.snapshot(fixture.settingScope)
        XCTAssertEqual(initial.revision.rawValue, 0)
        XCTAssertTrue(initial.settings.isEmpty)

        let createPlan = try await repository.preview(
            fixture.draft(base: initial, value: "first"),
            expectedRevision: 0
        )
        let created = try await repository.commit(createPlan)
        XCTAssertEqual(created.revision.rawValue, 1)
        XCTAssertEqual(created.setting(fixture.settingID)?.value, try SettingValue(string: "first"))

        let updatePlan = try await repository.preview(
            fixture.draft(base: created, value: "second"),
            expectedRevision: 1
        )
        let updated = try await repository.commit(updatePlan)
        XCTAssertEqual(updated.revision.rawValue, 2)
        XCTAssertEqual(updated.setting(fixture.settingID)?.value, try SettingValue(string: "second"))

        let resetPlan = try await repository.preview(
            fixture.resetDraft(base: updated),
            expectedRevision: 2
        )
        let reset = try await repository.commit(resetPlan)
        XCTAssertEqual(reset.revision.rawValue, 3)
        XCTAssertEqual(reset.setting(fixture.settingID)?.value, try SettingValue(string: "upstream"))

        try await store.close()
        let reopenedStore = fixture.makeStore()
        let reopened = try fixture.makeRepository(store: reopenedStore)
        let restored = try await reopened.snapshot(fixture.settingScope)
        XCTAssertEqual(restored, reset)
        try await reopenedStore.close()
    }

    func testStaleRevisionAndConcurrentPlansCannotOverwriteLastGoodState() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let initial = try await repository.snapshot(fixture.settingScope)
        let firstPlan = try await repository.preview(fixture.draft(base: initial, value: "one"), expectedRevision: 0)
        let secondPlan = try await repository.preview(fixture.draft(base: initial, value: "two"), expectedRevision: 0)
        _ = try await repository.commit(firstPlan)

        do {
            _ = try await repository.commit(secondPlan)
            XCTFail("A stale plan must not overwrite a committed snapshot.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let current = try await repository.snapshot(fixture.settingScope)
        XCTAssertEqual(current.revision.rawValue, 1)
        XCTAssertEqual(current.setting(fixture.settingID)?.value, try SettingValue(string: "one"))
        try await store.close()
    }

    func testUnknownAfterSaveReconcilesExactAttemptWithoutReplayingWrite() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let initial = try await repository.snapshot(fixture.settingScope)
        let plan = try await repository.preview(
            fixture.draft(base: initial, value: "durable"),
            expectedRevision: 0
        )

        await store.armFaultForTesting(.unknownAfterSave)
        do {
            _ = try await repository.commit(plan)
            XCTFail("An unknown save outcome must be surfaced before reconciliation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unknownOutcome)
        }

        // Reopen before retrying: the persisted operation attempt, rather than an in-memory
        // plan cache, must reconcile the outcome without creating revision 2.
        try await store.close()
        let reopenedStore = fixture.makeStore()
        let reopenedRepository = try fixture.makeRepository(store: reopenedStore)
        let reconciled = try await reopenedRepository.commit(plan)
        XCTAssertEqual(reconciled.revision.rawValue, 1)
        XCTAssertEqual(reconciled.setting(fixture.settingID)?.value, try SettingValue(string: "durable"))
        let current = try await reopenedRepository.snapshot(fixture.settingScope)
        XCTAssertEqual(current, reconciled)
        try await reopenedStore.close()
    }

    func testUnknownAfterSaveReconcilesAfterAnUnrelatedLaterCommit() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let initial = try await repository.snapshot(fixture.settingScope)
        let uncertainPlan = try await repository.preview(
            fixture.draft(base: initial, value: "uncertain"),
            expectedRevision: 0
        )

        await store.armFaultForTesting(.unknownAfterSave)
        do {
            _ = try await repository.commit(uncertainPlan)
            XCTFail("An unknown save outcome must be surfaced before reconciliation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unknownOutcome)
        }

        // A separate committed revision must not erase the durable identity of the uncertain
        // attempt. Retrying the original plan must return revision 1, not replay it at revision 3.
        let later = try await repository.snapshot(fixture.settingScope)
        let laterPlan = try await repository.preview(
            fixture.draft(base: later, value: "later"),
            expectedRevision: later.revision.rawValue
        )
        _ = try await repository.commit(laterPlan)

        try await store.close()
        let reopenedStore = fixture.makeStore()
        let reopenedRepository = try fixture.makeRepository(store: reopenedStore)
        let reconciled = try await reopenedRepository.commit(uncertainPlan)
        XCTAssertEqual(reconciled.revision.rawValue, 1)
        XCTAssertEqual(reconciled.setting(fixture.settingID)?.value, try SettingValue(string: "uncertain"))
        let current = try await reopenedRepository.snapshot(fixture.settingScope)
        XCTAssertEqual(current.revision.rawValue, 2)
        XCTAssertEqual(current.setting(fixture.settingID)?.value, try SettingValue(string: "later"))
        try await reopenedStore.close()
    }

    func testInvalidCandidateDoesNotPartiallyAcceptAndPreservesExistingState() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let initial = try await repository.snapshot(fixture.settingScope)
        let valid = try await repository.preview(fixture.draft(base: initial, value: "good"), expectedRevision: 0)
        let committed = try await repository.commit(valid)

        let invalidChange = SettingChange(
            identity: SettingIdentity(id: fixture.settingID, scope: fixture.settingScope),
            action: .set(SettingValue(integer: 7))
        )
        let invalidDraft = try ConfigDraft(
            scope: fixture.settingScope,
            baseSnapshotID: committed.id,
            context: fixture.context(revision: committed.revision.rawValue),
            changes: [invalidChange]
        )
        do {
            _ = try await repository.preview(invalidDraft, expectedRevision: committed.revision.rawValue)
            XCTFail("Wrong typed values must be rejected before persistence.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let after = try await repository.snapshot(fixture.settingScope)
        XCTAssertEqual(after, committed)
        try await store.close()
    }

    func testWrongScopeExpiredContextAndGenerationProviderFailClosed() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let initial = try await repository.snapshot(fixture.settingScope)
        let otherInstallation = InstallationID(rawValue: UUID())
        let otherScope = try SettingScope(installationID: otherInstallation)
        let wrongScopeDraft = try ConfigDraft(
            scope: otherScope,
            baseSnapshotID: ConfigSnapshotID(
                scope: otherScope.identity,
                schemaVersion: 1,
                revision: ConfigurationRevision(rawValue: 0)
            ),
            context: try FrozenContext(
                operationID: fixture.operationID,
                scope: otherScope.identity,
                configurationRevision: ConfigurationRevision(rawValue: 0),
                generations: fixture.generations,
                deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)),
                interactionPolicy: .foreground
            ),
            changes: [SettingChange.set(try SettingValue(string: "wrong"), for: SettingIdentity(id: fixture.settingID, scope: otherScope))]
        )
        do {
            _ = try await repository.preview(wrongScopeDraft, expectedRevision: 0)
            XCTFail("A different installation must not be opened through this repository.")
        } catch let failure as Failure {
            XCTAssertTrue([.unavailable, .staleGeneration].contains(failure.code))
        }

        let expiredContext = try fixture.context(
            revision: initial.revision.rawValue,
            deadline: Date(timeIntervalSinceNow: -1)
        )
        let expiredDraft = try ConfigDraft(
            scope: fixture.settingScope,
            baseSnapshotID: initial.id,
            context: expiredContext,
            changes: [SettingChange.set(try SettingValue(string: "expired"), for: SettingIdentity(id: fixture.settingID, scope: fixture.settingScope))]
        )
        do {
            _ = try await repository.preview(expiredDraft, expectedRevision: 0)
            XCTFail("Expired contexts must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }

        let changingScope = try SettingScope(
            installationID: fixture.installationID,
            accountID: AccountID(fixture.id(22))
        )
        let changingGenerations = ContextGenerations(account: AccountGeneration(rawValue: 9))
        let changingFence = ConfigurationGenerationFenceCoordinator(
            initial: [changingScope.identity: changingGenerations],
            clock: fixture.clock
        )
        let changingStore = fixture.makeStore(rootURL: fixture.rootURL.appendingPathComponent("changing"))
        let changing = ConfigurationRepository(
            store: changingStore,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: { _ in changingGenerations },
            clock: fixture.clock,
            generationFence: changingFence
        )
        let changingSnapshot = try await changing.snapshot(changingScope)
        let changingDraft = try fixture.draft(
            base: changingSnapshot,
            value: "generation",
            scope: changingScope,
            generations: fixture.generations
        )
        do {
            _ = try await changing.preview(changingDraft, expectedRevision: 0)
            XCTFail("Independent generation evidence must reject a stale context.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        try await store.close()
        try await changingStore.close()
    }

    func testGenerationChangeAfterAsyncReadIsRejectedBeforeCommit() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let accountScope = fixture.accountScope
        let oldGenerations = ContextGenerations(account: AccountGeneration(rawValue: 1))
        let newGenerations = ContextGenerations(account: AccountGeneration(rawValue: 2))
        // snapshot (2 checks), preview (2 checks), then commit's pre-transaction checks. Keep
        // six observations old so the seventh, immediately before mutation admission, is stale.
        let sequence = GenerationSequence(values: [
            oldGenerations, oldGenerations, oldGenerations, oldGenerations, oldGenerations,
            oldGenerations, newGenerations
        ])
        let fence = ConfigurationGenerationFenceCoordinator(
            initial: [accountScope.identity: oldGenerations],
            clock: fixture.clock
        )
        let store = fixture.makeStore()
        let repository = ConfigurationRepository(
            store: store,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: { _ in await sequence.next() },
            clock: fixture.clock,
            generationFence: fence
        )

        let initial = try await repository.snapshot(accountScope)
        let plan = try await repository.preview(
            fixture.draft(
                base: initial,
                value: "must-not-commit",
                scope: accountScope,
                generations: oldGenerations
            ),
            expectedRevision: 0
        )

        do {
            _ = try await repository.commit(plan)
            XCTFail("A generation change observed across an asynchronous commit must reject the write.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let verificationRepository = ConfigurationRepository(
            store: store,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: oldGenerations,
            clock: fixture.clock,
            generationFence: ConfigurationGenerationFenceCoordinator(
                initial: [accountScope.identity: oldGenerations],
                clock: fixture.clock
            )
        )
        let after = try await verificationRepository.snapshot(accountScope)
        XCTAssertEqual(after.revision.rawValue, 0)
        XCTAssertTrue(after.settings.isEmpty)
        try await store.close()
    }

    func testGenerationChangeAfterDurableCommitIsUnknownNotSuccess() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let accountScope = fixture.accountScope
        let oldGenerations = ContextGenerations(account: AccountGeneration(rawValue: 1))
        let newGenerations = ContextGenerations(account: AccountGeneration(rawValue: 2))
        // Keep the authority stable through the read/validation boundaries, then transition it
        // before the repository publishes the durable commit result.
        let sequence = GenerationSequence(values: Array(repeating: oldGenerations, count: 7) + [newGenerations])
        let fence = ConfigurationGenerationFenceCoordinator(
            initial: [accountScope.identity: oldGenerations],
            clock: fixture.clock
        )
        let store = fixture.makeStore()
        let repository = ConfigurationRepository(
            store: store,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: { _ in await sequence.next() },
            clock: fixture.clock,
            generationFence: fence
        )

        let initial = try await repository.snapshot(accountScope)
        let plan = try await repository.preview(
            fixture.draft(
                base: initial,
                value: "committed-but-uncertain",
                scope: accountScope,
                generations: oldGenerations
            ),
            expectedRevision: 0
        )

        do {
            _ = try await repository.commit(plan)
            XCTFail("A generation change observed after the durable write must not be reported as success.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unknownOutcome)
            XCTAssertEqual(failure.effectCertainty, .unknown)
        }

        // The write is durable, but only an authority-bound reader may reconcile it. The current
        // generation remains new and therefore is not allowed to expose the old snapshot.
        let oldAuthorityRepository = ConfigurationRepository(
            store: store,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: oldGenerations,
            clock: fixture.clock,
            generationFence: ConfigurationGenerationFenceCoordinator(
                initial: [accountScope.identity: oldGenerations],
                clock: fixture.clock
            )
        )
        let persisted = try await oldAuthorityRepository.snapshot(accountScope)
        XCTAssertEqual(persisted.revision.rawValue, 1)
        XCTAssertEqual(
            persisted.setting(fixture.settingID)?.value,
            try SettingValue(string: "committed-but-uncertain")
        )
        try await store.close()
    }

    func testGenerationChangeAfterDurableCommitTerminatesObserversWithoutPublishingStaleSnapshot() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let scope = fixture.accountScope
        let oldGenerations = ContextGenerations(account: AccountGeneration(rawValue: 1))
        let newGenerations = ContextGenerations(account: AccountGeneration(rawValue: 2))
        let fence = PostCommitGenerationTransitionFence(
            initial: [scope.identity: oldGenerations],
            afterMutation: [scope.identity: newGenerations]
        )
        let store = fixture.makeStore()
        let repository = ConfigurationRepository(
            store: store,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: { requested in try await fence.currentGenerations(for: requested.identity) },
            clock: fixture.clock,
            generationFence: fence
        )

        let initial = try await repository.snapshot(scope)
        let stream = try await repository.observeSnapshots(scope)
        let initialDelivery = expectation(description: "The existing generation is delivered first")
        let listener = Task { @MainActor in
            var updates = stream.makeAsyncIterator()
            do {
                guard try await updates.next() != nil else { return ConfigurationSnapshotStreamOutcome.ended }
                initialDelivery.fulfill()
                do {
                    guard let next = try await updates.next() else { return .ended }
                    return .snapshot(next)
                } catch {
                    return .failure((error as? Failure)?.code)
                }
            } catch {
                return .failure((error as? Failure)?.code)
            }
        }
        await fulfillment(of: [initialDelivery], timeout: 1.0)
        let currentBeforeCommit = try await fence.currentGenerations(for: scope.identity)
        XCTAssertEqual(currentBeforeCommit, oldGenerations)
        XCTAssertEqual(initial.revision.rawValue, 0)

        let plan = try await repository.preview(
            fixture.draft(
                base: initial,
                value: "committed-under-retired-generation",
                scope: scope,
                generations: oldGenerations
            ),
            expectedRevision: initial.revision.rawValue
        )
        do {
            _ = try await repository.commit(plan)
            XCTFail("The commit cannot be reported as current after its owner generation changes.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unknownOutcome)
            XCTAssertEqual(failure.effectCertainty, .unknown)
        }

        switch await listener.value {
        case .failure(.unknownOutcome): break
        case .snapshot(let snapshot):
            XCTFail("A stale generation snapshot was published at revision \(snapshot.revision.rawValue).")
        case .failure(let code):
            XCTFail("The observer ended with the wrong failure: \(String(describing: code)).")
        case .ended:
            XCTFail("The observer must receive an explicit recovery-required failure.")
        }

        let persistedRecord = try await store.readLatestConfiguration(
            scope: scope,
            generations: oldGenerations,
            schema: fixture.schema
        )
        let persisted = try XCTUnwrap(persistedRecord)
        XCTAssertEqual(persisted.revision.rawValue, 1)
        XCTAssertEqual(
            persisted.setting(fixture.settingID)?.value,
            try SettingValue(string: "committed-under-retired-generation")
        )
        try await store.close()
    }

    func testGenerationProbeFailureAfterDurableCommitIsUnknownNotUnavailable() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let sequence = PostCommitGenerationFailureSequence(
            expected: fixture.generations,
            successfulReads: 7
        )
        let fence = ConfigurationGenerationFenceCoordinator(
            initial: [fixture.settingScope.identity: fixture.generations],
            clock: fixture.clock
        )
        let store = fixture.makeStore()
        let repository = ConfigurationRepository(
            store: store,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: { _ in try await sequence.next() },
            clock: fixture.clock,
            generationFence: fence
        )

        let initial = try await repository.snapshot(fixture.settingScope)
        let plan = try await repository.preview(
            fixture.draft(base: initial, value: "probe-fails-after-commit"),
            expectedRevision: 0
        )

        do {
            _ = try await repository.commit(plan)
            XCTFail("A post-commit authority probe failure must not be reported as success.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unknownOutcome)
            XCTAssertEqual(failure.effectCertainty, .unknown)
        }

        let oldAuthorityRepository = ConfigurationRepository(
            store: store,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: fixture.generations,
            clock: fixture.clock,
            generationFence: ConfigurationGenerationFenceCoordinator(
                initial: [fixture.settingScope.identity: fixture.generations],
                clock: fixture.clock
            )
        )
        let persisted = try await oldAuthorityRepository.snapshot(fixture.settingScope)
        XCTAssertEqual(persisted.revision.rawValue, 1)
        XCTAssertEqual(
            persisted.setting(fixture.settingID)?.value,
            try SettingValue(string: "probe-fails-after-commit")
        )
        try await store.close()
    }

    func testCancelledPostCommitGenerationProbeDoesNotPublishUnverifiedSnapshot() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let nextGenerations = ContextGenerations(account: AccountGeneration(rawValue: 2))
        let fence = PostCommitGenerationTransitionFence(
            initial: [fixture.settingScope.identity: fixture.generations],
            afterMutation: [fixture.settingScope.identity: nextGenerations]
        )
        let store = fixture.makeStore()
        let repository = ConfigurationRepository(
            store: store,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: { requested in
                try await fence.authoritativeGenerations(for: requested.identity)
            },
            clock: fixture.clock,
            generationFence: fence
        )

        let initial = try await repository.snapshot(fixture.settingScope)
        let stream = try await repository.observeSnapshots(fixture.settingScope)
        let initialDelivery = expectation(description: "The original generation is delivered first")
        let listener = Task { @MainActor in
            var updates = stream.makeAsyncIterator()
            do {
                guard try await updates.next() != nil else { return ConfigurationSnapshotStreamOutcome.ended }
                initialDelivery.fulfill()
                do {
                    guard let next = try await updates.next() else { return .ended }
                    return .snapshot(next)
                } catch {
                    return .failure((error as? Failure)?.code)
                }
            } catch {
                return .failure((error as? Failure)?.code)
            }
        }
        await fulfillment(of: [initialDelivery], timeout: 1.0)
        let plan = try await repository.preview(
            fixture.draft(base: initial, value: "durable-but-unverified"),
            expectedRevision: initial.revision.rawValue
        )

        do {
            _ = try await repository.commit(plan)
            XCTFail("A cancelled post-commit authority check cannot publish the old generation as current.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unknownOutcome)
            XCTAssertEqual(failure.effectCertainty, .unknown)
        }

        switch await listener.value {
        case .failure(.unknownOutcome): break
        case .snapshot(let snapshot):
            XCTFail("An unverified snapshot was published at revision \(snapshot.revision.rawValue).")
        case .failure(let code):
            XCTFail("The observer ended with the wrong failure: \(String(describing: code)).")
        case .ended:
            XCTFail("The observer must receive an explicit recovery-required failure.")
        }

        let persisted = try await store.readLatestConfiguration(
            scope: fixture.settingScope,
            generations: fixture.generations,
            schema: fixture.schema
        )
        XCTAssertEqual(persisted?.revision.rawValue, 1)
        XCTAssertEqual(
            persisted?.setting(fixture.settingID)?.value,
            try SettingValue(string: "durable-but-unverified")
        )
        try await store.close()
    }

    func testProtectedImportRemainsUnavailableAndDiagnosticsAreRedacted() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let digest = try SHA256Digest(bytes: Data(repeating: 0xA5, count: 32))
        let artifact = try ArtifactRef(
            id: ArtifactID(
                digest: ArtifactContentDigest(digest: digest),
                kind: ArtifactKindID(rawValue: "cfg")
            ),
            byteCount: 10,
            storageReferenceID: fixture.id(40)
        )
        do {
            _ = try await repository.importCandidate(artifact, scope: fixture.settingScope)
            XCTFail("Opaque artifact references cannot be imported without an M08 protected reader.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
            XCTAssertFalse(String(describing: failure).contains(String(repeating: "A5", count: 32)))
        }
        let reader = ImportArtifactReader(artifact: artifact, settingID: fixture.settingID, clock: fixture.clock)
        let readerOnly = ConfigurationRepository(
            store: store, schema: fixture.schema, settingSchema: fixture.settingSchema,
            currentGenerations: fixture.generations, clock: fixture.clock,
            generationFence: ConfigurationGenerationFenceCoordinator(
                initial: [fixture.settingScope.identity: fixture.generations], clock: fixture.clock
            ),
            artifactReader: reader
        )
        do {
            _ = try await readerOnly.importCandidate(artifact, scope: fixture.settingScope)
            XCTFail("An unpaired reader must stay unavailable until the original owner also provides retention authority.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        let acquisitions = await reader.acquireCount
        XCTAssertEqual(acquisitions, 0)
        XCTAssertEqual(fixture.settingSchema.description, "SettingSchema(<redacted>)")
        try await store.close()
    }

    func testProtectedImportUsesOwnerLeaseAndDurableRetentionReceipt() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let store = fixture.makeStore()
        let fence = ConfigurationGenerationFenceCoordinator(
            initial: [fixture.settingScope.identity: fixture.generations],
            clock: fixture.clock
        )
        let digest = try SHA256Digest(bytes: Data(repeating: 0x2A, count: 32))
        let artifact = try ArtifactRef(
            id: ArtifactID(
                digest: ArtifactContentDigest(digest: digest),
                kind: ArtifactKindID(rawValue: "cfg")
            ),
            byteCount: 32,
            storageReferenceID: fixture.id(41)
        )
        let reader = ImportArtifactReader(
            artifact: artifact,
            settingID: fixture.settingID,
            clock: fixture.clock
        )
        let authority = ImportRetentionAuthority(clock: fixture.clock)
        let repository = ConfigurationRepository(
            store: store,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: { scope in
                try await fence.currentGenerations(for: scope.identity)
            },
            clock: fixture.clock,
            generationFence: fence,
            artifactReader: reader,
            retentionAuthority: authority
        )

        let plan = try await repository.importCandidate(artifact, scope: fixture.settingScope)
        XCTAssertEqual(plan.importCandidate?.artifact, artifact)
        let releasesAfterPreview = await reader.releaseCount
        let authorizationsAfterPreview = await authority.authorizeCount
        XCTAssertEqual(releasesAfterPreview, 1, "Preview must release its temporary read lease.")
        XCTAssertEqual(authorizationsAfterPreview, 0, "Preview must not retain a plan-scoped approval.")
        let committed = try await repository.commit(plan)
        XCTAssertEqual(committed.setting(fixture.settingID)?.value, try SettingValue(string: "imported"))
        XCTAssertEqual(committed.revision.rawValue, 1)
        let releasesAfterCommit = await reader.releaseCount
        let authorizationsAfterCommit = await authority.authorizeCount
        let abandonmentsAfterCommit = await authority.abandonCount
        XCTAssertEqual(releasesAfterCommit, 2, "Commit must release its short-lived verification lease.")
        XCTAssertEqual(authorizationsAfterCommit, 1)
        XCTAssertEqual(abandonmentsAfterCommit, 0)
        let retained = try await store.configurationRetention(
            id: plan.id,
            scope: fixture.settingScope.identity,
            generations: fixture.generations
        )
        XCTAssertEqual(retained?.artifact, artifact)
        XCTAssertEqual(retained?.state, .retained)

        // The durable receipt, not an in-memory lease or owner acknowledgement, reconciles an
        // exact retry after restart. No second reader or retention approval is supplied.
        try await store.close()
        let reopenedStore = fixture.makeStore()
        let reopened = ConfigurationRepository(
            store: reopenedStore,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: fixture.generations,
            clock: fixture.clock,
            generationFence: ConfigurationGenerationFenceCoordinator(
                initial: [fixture.settingScope.identity: fixture.generations],
                clock: fixture.clock
            )
        )
        let reconciled = try await reopened.commit(plan)
        XCTAssertEqual(reconciled, committed)
        XCTAssertEqual(reconciled.revision.rawValue, 1)
        try await reopenedStore.close()
    }

    func testDifferentPlanCannotReconcileWithTheSameAttemptAndSnapshotID() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let initial = try await repository.snapshot(fixture.settingScope)
        let original = try await repository.preview(fixture.draft(base: initial, value: "first"), expectedRevision: 0)
        let different = try await repository.preview(fixture.draft(base: initial, value: "different"), expectedRevision: 0)
        let conflicting = try ChangePlan(id: original.id, validation: different.validation)
        let committed = try await repository.commit(original)
        let beforeRetry = try await store.recoveryStoreRevision(schema: fixture.schema)
        try await store.close()

        let reopened = fixture.makeStore()
        let restored = try fixture.makeRepository(store: reopened)
        do {
            _ = try await restored.commit(conflicting)
            XCTFail("A different candidate must not inherit the durable commit.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let exact = try await restored.commit(original)
        let afterRetry = try await reopened.recoveryStoreRevision(schema: fixture.schema)
        XCTAssertEqual(exact, committed)
        XCTAssertEqual(afterRetry, beforeRetry)
        try await reopened.close()
    }

    func testInterveningWriteFromSeparateRepositoryInvalidatesMutationAdmission() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let competing = try fixture.makeRepository(store: store)
        let accountBase = try await competing.snapshot(fixture.accountScope)
        let otherPlan = try await competing.preview(
            fixture.draft(base: accountBase, value: "other scope", scope: fixture.accountScope),
            expectedRevision: 0
        )
        let artifact = try fixture.configurationArtifact()
        let reader = ImportArtifactReader(artifact: artifact, settingID: fixture.settingID, clock: fixture.clock)
        let authority = ImportRetentionAuthority(clock: fixture.clock)
        let fence = InterleavingConfigurationFence(base: ConfigurationGenerationFenceCoordinator(
            initial: [fixture.settingScope.identity: fixture.generations], clock: fixture.clock
        )) {
            _ = try await competing.commit(otherPlan)
        }
        let repository = ConfigurationRepository(
            store: store,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: fixture.generations,
            clock: fixture.clock,
            generationFence: fence,
            artifactReader: reader,
            retentionAuthority: authority
        )
        let plan = try await repository.importCandidate(artifact, scope: fixture.settingScope)
        do {
            _ = try await repository.commit(plan)
            XCTFail("An intervening store write invalidates the configuration write checkpoint.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let saved = try await competing.snapshot(fixture.accountScope)
        let unchanged = try await repository.snapshot(fixture.settingScope)
        let page = await repository.retainedReferenceInventoryPage(for: fixture.settingScope.identity)
        let abandoned = await authority.abandonCount
        XCTAssertEqual(saved.setting(fixture.settingID)?.value, try SettingValue(string: "other scope"))
        XCTAssertEqual(unchanged.revision.rawValue, 0)
        XCTAssertEqual(page.entries, [])
        XCTAssertEqual(abandoned, 1)
        try await store.close()
    }

    func testConfigurationImportAdmitsAfterOwnerPreparationChangesAnUnrelatedStoreScope() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let competing = try fixture.makeRepository(store: store)
        let accountBase = try await competing.snapshot(fixture.accountScope)
        let ownerPreparation = try await competing.preview(
            fixture.draft(base: accountBase, value: "owner preparation", scope: fixture.accountScope),
            expectedRevision: 0
        )
        let artifact = try fixture.configurationArtifact()
        let authority = ImportRetentionAuthority(clock: fixture.clock, onAuthorize: {
            _ = try await competing.commit(ownerPreparation)
        })
        let repository = ConfigurationRepository(
            store: store,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: fixture.generations,
            clock: fixture.clock,
            generationFence: ConfigurationGenerationFenceCoordinator(
                initial: [fixture.settingScope.identity: fixture.generations], clock: fixture.clock
            ),
            artifactReader: ImportArtifactReader(artifact: artifact, settingID: fixture.settingID, clock: fixture.clock),
            retentionAuthority: authority
        )
        let plan = try await repository.importCandidate(artifact, scope: fixture.settingScope)
        let saved = try await repository.commit(plan)
        let inventory = await repository.retainedReferenceInventoryPage(for: fixture.settingScope.identity)
        XCTAssertEqual(saved.revision.rawValue, 1)
        XCTAssertEqual(inventory.entries.map(\.reference.id), [plan.id])
        XCTAssertEqual(inventory.revision?.value, 2)
        try await store.close()
    }

    func testScopeKeepsSavedConfigurationAcrossAValidatedGenerationChange() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let scope = fixture.accountScope
        let old = ContextGenerations(account: AccountGeneration(rawValue: 1))
        let new = ContextGenerations(account: AccountGeneration(rawValue: 2))
        let fence = ConfigurationGenerationFenceCoordinator(initial: [scope.identity: old], clock: fixture.clock)
        let repository = ConfigurationRepository(
            store: store, schema: fixture.schema, settingSchema: fixture.settingSchema,
            currentGenerations: { try await fence.currentGenerations(for: $0.identity) },
            clock: fixture.clock, generationFence: fence
        )
        let initial = try await repository.snapshot(scope)
        let first = try await repository.preview(fixture.draft(base: initial, value: "saved", scope: scope, generations: old), expectedRevision: 0)
        let saved = try await repository.commit(first)
        let obsolete = try await repository.preview(fixture.draft(base: saved, value: "stale", scope: scope, generations: old), expectedRevision: 1)
        try await fence.replace(new, for: scope.identity)

        let restored = try await repository.snapshot(scope)
        XCTAssertEqual(restored, saved)
        do {
            _ = try await repository.commit(obsolete)
            XCTFail("The old operation generation must stay stale.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let fresh = try await repository.preview(fixture.draft(base: restored, value: "updated", scope: scope, generations: new), expectedRevision: 1)
        let updated = try await repository.commit(fresh)
        XCTAssertEqual(updated.revision.rawValue, 2)
        XCTAssertEqual(updated.setting(fixture.settingID)?.value, try SettingValue(string: "updated"))
        try await store.close()
    }

    func testRawConfigurationBatchCannotBypassWriterAdmission() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let initial = try await repository.snapshot(fixture.settingScope)
        let plan = try await repository.preview(fixture.draft(base: initial, value: "alternate path"), expectedRevision: 0)
        let batch = try OwnerMutationPlan(
            id: plan.id, owner: .configuration,
            operation: OperationIdentity(operationID: fixture.operationID, attemptID: AttemptID(rawValue: plan.id)),
            scope: fixture.settingScope.identity, generations: fixture.generations,
            deadline: MonotonicDeadline.after(nanoseconds: 1_000_000_000, using: fixture.clock),
            mutations: [.upsert(.configuration(ConfigSnapshot(id: plan.proposedSnapshotID, scope: fixture.settingScope, settings: [])))]
        )
        let revision = try await store.revision(for: fixture.settingScope.identity, generations: fixture.generations)
        do {
            _ = try await store.commit(.ownerChanges(batch), expectedRevision: revision)
            XCTFail("Configuration writes must use the revision-bound repository.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        let latest = try await repository.snapshot(fixture.settingScope)
        XCTAssertEqual(latest, initial)
        try await store.close()
    }

    func testAccountAndProviderSettingsHaveDistinctPersistedKeysAndRetryReceipts() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let scopes = try [
            fixture.accountScope,
            SettingScope(identity: fixture.accountScope.identity, providerID: ProviderID(rawValue: "first")),
            SettingScope(identity: fixture.accountScope.identity, providerID: ProviderID(rawValue: "second"))
        ]
        let (store, repository, _, _) = try makeInventoryRepository(fixture: fixture, scopes: [fixture.accountScope])
        var plans: [ChangePlan] = []
        var saved: [ConfigSnapshot] = []
        for (index, scope) in scopes.enumerated() {
            let empty = try await repository.snapshot(scope)
            XCTAssertTrue(empty.settings.isEmpty)
            let plan = try await repository.preview(
                fixture.draft(base: empty, value: "scope \(index)", scope: scope), expectedRevision: 0
            )
            plans.append(plan)
            saved.append(try await repository.commit(plan))
        }
        XCTAssertEqual(Set(saved.map(\.id)).count, 1, "The shared ID requires the exact SettingScope at the M02 boundary.")
        try await store.close()

        let reopened = fixture.makeStore()
        let restored = try fixture.makeRepository(store: reopened)
        for (index, plan) in plans.enumerated() {
            let snapshot = try await restored.snapshot(plan.scope)
            let retry = try await restored.commit(plan)
            XCTAssertEqual(snapshot, saved[index])
            XCTAssertEqual(retry, saved[index])
        }
        try await reopened.close()
    }

    func testLegacyConfigurationSurvivesWriterUpgradeAndCanBeReset() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let legacySchema = try StoreSchema(id: fixture.schema.id, version: 1, minimumReadableVersion: 1)
        let scope = fixture.settingScope
        let legacy = fixture.makeStore()
        guard case .ready = try await legacy.open(legacySchema) else { return XCTFail("Legacy fixture did not open.") }
        let snapshot = try ConfigSnapshot(
            id: ConfigSnapshotID(scope: scope.identity, schemaVersion: 1, revision: ConfigurationRevision(rawValue: 1)),
            scope: scope,
            settings: [ConfigurationSetting(identity: SettingIdentity(id: fixture.settingID, scope: scope),
                                            value: SettingValue(string: "legacy"), businessOwner: .application)]
        )
        let batch = try OwnerMutationPlan(
            id: fixture.id(82), owner: .configuration,
            operation: OperationIdentity(operationID: fixture.operationID, attemptID: AttemptID(rawValue: fixture.id(82))),
            scope: scope.identity, generations: fixture.generations,
            deadline: MonotonicDeadline.after(nanoseconds: 1_000_000_000, using: fixture.clock),
            mutations: [.upsert(.configuration(snapshot))]
        )
        let legacyRevision = try await legacy.revision(for: scope.identity, generations: fixture.generations)
        _ = try await legacy.commit(.ownerChanges(batch), expectedRevision: legacyRevision)
        try await legacy.close()

        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let restored = try await repository.snapshot(scope)
        XCTAssertEqual(restored, snapshot)
        let reset = try await repository.preview(fixture.resetDraft(base: restored), expectedRevision: 1)
        let committed = try await repository.commit(reset)
        XCTAssertEqual(committed.revision.rawValue, 2)
        XCTAssertEqual(committed.setting(fixture.settingID)?.value, try SettingValue(string: "upstream"))
        let inventory = await repository.retainedReferenceInventoryPage(for: scope.identity)
        XCTAssertTrue(inventory.entries.isEmpty)
        guard case .complete = inventory.end else { return XCTFail("A reset cannot create retained metadata.") }
        try await store.close()
    }

    #if os(macOS)
    func testArchivedV2WriterCanCommitBeforeUpgradeAndIsExcludedAfterward() async throws {
        guard let probe = ProcessInfo.processInfo.environment["BYSTORE_CFG0003_V2_WRITER"] else {
            throw XCTSkip("Run the host persistence harness with --configuration-writer to build the actual V2 writer.")
        }
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        func runV2(_ mode: String) throws -> String {
            let process = Process()
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            process.executableURL = URL(fileURLWithPath: probe)
            process.arguments = [
                fixture.rootURL.path, fixture.installationID.rawValue.uuidString,
                fixture.schema.id.rawValue.uuidString, mode
            ]
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let result = String(decoding: data, as: UTF8.self)
            XCTAssertEqual(process.terminationStatus, 0, result)
            return result
        }

        XCTAssertTrue(try runV2("seed").contains("V2 open: ready; owner commit: revision 1"))
        let v2 = try StoreSchema(id: fixture.schema.id, version: 2, minimumReadableVersion: 1)
        let legacy = fixture.makeStore()
        guard case .ready(let oldRevision) = try await legacy.open(v2) else { return XCTFail("Missing actual V2 store.") }
        XCTAssertEqual(oldRevision.schemaVersion, 2)
        XCTAssertEqual(oldRevision.value, 1)
        try await legacy.close()

        do {
            try PrivateStore.validatePersistentRowsForWriterUpgrade(
                at: fixture.rootURL.appendingPathComponent(StoreMigrator.storeFileName),
                installationID: fixture.installationID,
                schema: v2,
                model: PrivateStore.makeModel()
            )
        } catch {
            XCTFail("Current V2 row validator rejected the archived writer store: \(String(reflecting: error))")
            return
        }

        // A separate V2 process already holding the writer lock must finish before the current writer
        // can promote its marker. This is independent of the post-upgrade version check.
        let holder = Process()
        let holderInput = Pipe()
        let holderOutput = Pipe()
        holder.executableURL = URL(fileURLWithPath: probe)
        holder.arguments = [
            fixture.rootURL.path, fixture.installationID.rawValue.uuidString,
            fixture.schema.id.rawValue.uuidString, "hold"
        ]
        holder.standardInput = holderInput
        holder.standardOutput = holderOutput
        try holder.run()
        defer { if holder.isRunning { holder.terminate() } }
        let ready = try holderOutput.fileHandleForReading.read(upToCount: 5)
        XCTAssertEqual(ready, Data("ready".utf8))
        let deniedWhileActive = fixture.makeStore()
        guard case .unavailable = try await deniedWhileActive.open(fixture.schema) else {
            return XCTFail("An attached V2 writer must delay the current writer migration.")
        }
        try holderInput.fileHandleForWriting.write(contentsOf: Data([1]))
        holder.waitUntilExit()
        XCTAssertEqual(holder.terminationStatus, 0)

        let store = fixture.makeStore()
        let upgraded = try await store.open(fixture.schema)
        guard case .ready(let promotedRevision) = upgraded else {
            let classification: String
            switch upgraded {
            case .locked(let failure), .unavailable(let failure), .corrupt(let failure):
                classification = failure.code.rawValue
            case .unsupportedSchema(let version):
                classification = "unsupported-schema-\(version)"
            case .migrationRequired(let version):
                classification = "migration-required-\(version)"
            case .ready:
                classification = "ready"
            }
            return XCTFail("The current writer could not upgrade the V2 store: \(classification).")
        }
        XCTAssertEqual(promotedRevision.schemaVersion, PrivateStore.configurationWriterSchemaVersion)
        XCTAssertEqual(
            promotedRevision.value,
            oldRevision.value + UInt64(promotedRevision.schemaVersion - oldRevision.schemaVersion)
        )
        let repository = try fixture.makeRepository(store: store)
        let before = try await repository.snapshot(fixture.settingScope)
        XCTAssertEqual(before.revision.rawValue, 1)
        XCTAssertEqual(before.setting(fixture.settingID)?.value, try SettingValue(string: "archived-v2"))
        try await store.close()

        XCTAssertTrue(try runV2("reject").contains("V2 open: integrityFailure; owner commit: unavailable"))
        let downgrade = fixture.makeStore()
        guard case .unsupportedSchema(actualVersion: PrivateStore.configurationWriterSchemaVersion) = try await downgrade.open(v2) else {
            return XCTFail("A V2 writer must reject the current configuration writer marker before reading or mutating it.")
        }
        try await downgrade.close()

        let reopened = fixture.makeStore()
        guard case .ready(let restoredRevision) = try await reopened.open(fixture.schema) else {
            return XCTFail("The current writer could not reopen after the rejected old write.")
        }
        let restored = try fixture.makeRepository(store: reopened)
        let after = try await restored.snapshot(fixture.settingScope)
        XCTAssertEqual(restoredRevision, promotedRevision)
        XCTAssertEqual(after, before)
        try await reopened.close()
    }
    #endif

    func testRetainedReferenceInventoryEmptyAndResetDoesNotCreateATombstone() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)

        let initial = try await repository.snapshot(fixture.settingScope)
        let update = try await repository.preview(
            fixture.draft(base: initial, value: "temporary"),
            expectedRevision: initial.revision.rawValue
        )
        let updated = try await repository.commit(update)
        let reset = try await repository.preview(
            fixture.resetDraft(base: updated),
            expectedRevision: updated.revision.rawValue
        )
        _ = try await repository.commit(reset)

        let page = await repository.retainedReferenceInventoryPage(for: fixture.settingScope.identity)
        XCTAssertEqual(page.entries, [])
        XCTAssertEqual(page.pageSize, ConfigurationRetainedReferenceInventoryPage.maximumPageSize)
        guard case .complete(let coverage) = page.end else {
            return XCTFail("A successfully examined empty scope must have terminal M02 coverage.")
        }
        XCTAssertEqual(coverage.retainedReferenceCount, 0)
        XCTAssertEqual(coverage.scope, fixture.settingScope.identity)

        let tooLarge = await repository.retainedReferenceInventoryPage(
            for: fixture.settingScope.identity,
            limit: ConfigurationRetainedReferenceInventoryPage.maximumPageSize + 1
        )
        XCTAssertEqual(tooLarge.entries, [])
        guard case .incomplete(.invalidRequest) = tooLarge.end else {
            return XCTFail("An over-limit request must be explicitly rejected.")
        }
        try await store.close()
    }

    func testRetainedReferenceInventoryIsBoundedOrderedAndRevisionStableAcrossPages() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let artifact = try fixture.configurationArtifact()
        let (store, repository, reader, authority) = try makeInventoryRepository(
            fixture: fixture,
            scopes: [fixture.settingScope]
        )
        let expectedIDs = try await seedRetainedReferences(
            count: 3,
            artifact: artifact,
            scope: fixture.settingScope,
            repository: repository
        )
        let releasesBeforeInventory = await reader.releaseCount
        let approvalsBeforeInventory = await authority.authorizeCount

        let first = await repository.retainedReferenceInventoryPage(
            for: fixture.settingScope.identity,
            limit: 2
        )
        XCTAssertEqual(first.entries.count, 2)
        guard case .next(let cursor) = first.end else {
            return XCTFail("Three references with a page limit of two must continue.")
        }
        XCTAssertEqual(cursor.revision, first.revision)

        let second = await repository.retainedReferenceInventoryPage(
            for: fixture.settingScope.identity,
            after: cursor,
            limit: 2
        )
        XCTAssertEqual(second.entries.count, 1)
        XCTAssertEqual(second.revision, first.revision)
        guard case .complete(let coverage) = second.end else {
            return XCTFail("The final page must close at the same revision.")
        }
        XCTAssertEqual(coverage.revision, first.revision)
        XCTAssertEqual(coverage.retainedReferenceCount, 3)

        let orderedIDs = first.entries.map { $0.reference.id } + second.entries.map { $0.reference.id }
        XCTAssertEqual(Set(orderedIDs), Set(expectedIDs))
        for entry in first.entries + second.entries {
            XCTAssertEqual(entry.reference.scope, fixture.settingScope.identity)
            XCTAssertEqual(entry.recordOperation, entry.reference.operation)
            XCTAssertGreaterThan(entry.recordRevision, 0)
            XCTAssertEqual(entry.originalArtifactAvailability, .notVerifiedByConfiguration)
        }

        // A stable revision and keyset produce the same deterministic ordering on an exact rescan.
        let repeated = await repository.retainedReferenceInventoryPage(
            for: fixture.settingScope.identity,
            limit: 2
        )
        guard case .next(let repeatedCursor) = repeated.end else {
            return XCTFail("The repeated scan should have the same first-page boundary.")
        }
        let repeatedFinal = await repository.retainedReferenceInventoryPage(
            for: fixture.settingScope.identity,
            after: repeatedCursor,
            limit: 2
        )
        XCTAssertEqual(orderedIDs, repeated.entries.map { $0.reference.id } + repeatedFinal.entries.map { $0.reference.id })
        let releaseCountAfterInventory = await reader.releaseCount
        let approvalCountAfterInventory = await authority.authorizeCount
        let currentStoreRevision = try await store.recoveryStoreRevision(schema: fixture.schema)
        XCTAssertEqual(releaseCountAfterInventory, releasesBeforeInventory)
        XCTAssertEqual(approvalCountAfterInventory, approvalsBeforeInventory)
        XCTAssertEqual(currentStoreRevision, first.revision)
        try await store.close()
    }

    func testRetainedReferenceInventoryRejectsScopeAndRevisionMismatchedCursors() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let artifact = try fixture.configurationArtifact()
        let (store, repository, _, _) = try makeInventoryRepository(
            fixture: fixture,
            scopes: [fixture.settingScope, fixture.accountScope]
        )
        _ = try await seedRetainedReferences(
            count: 3,
            artifact: artifact,
            scope: fixture.settingScope,
            repository: repository
        )

        let first = await repository.retainedReferenceInventoryPage(
            for: fixture.settingScope.identity,
            limit: 1
        )
        guard case .next(let cursor) = first.end else {
            return XCTFail("The fixture must create a continuation cursor.")
        }
        let wrongScope = await repository.retainedReferenceInventoryPage(
            for: fixture.accountScope.identity,
            after: cursor,
            limit: 1
        )
        XCTAssertEqual(wrongScope.entries, [])
        guard case .incomplete(.stale) = wrongScope.end else {
            return XCTFail("A cursor must not disclose another scope's records.")
        }

        let concurrentMetadataMutation = try await repository.importCandidate(
            artifact,
            scope: fixture.settingScope
        )
        _ = try await repository.commit(concurrentMetadataMutation)
        let stale = await repository.retainedReferenceInventoryPage(
            for: fixture.settingScope.identity,
            after: cursor,
            limit: 1
        )
        XCTAssertEqual(stale.entries, [])
        guard case .incomplete(.stale) = stale.end else {
            return XCTFail("A retained-metadata mutation between pages must invalidate continuation.")
        }
        try await store.close()
    }

    func testRetainedReferenceInventoryCursorResumesAfterPersistentStoreReopen() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let artifact = try fixture.configurationArtifact()
        let (store, repository, _, _) = try makeInventoryRepository(
            fixture: fixture,
            scopes: [fixture.settingScope]
        )
        _ = try await seedRetainedReferences(
            count: 3,
            artifact: artifact,
            scope: fixture.settingScope,
            repository: repository
        )
        let first = await repository.retainedReferenceInventoryPage(
            for: fixture.settingScope.identity,
            limit: 1
        )
        guard case .next(let cursor) = first.end else {
            return XCTFail("The fixture must create a continuation cursor.")
        }
        try await store.close()

        let reopenedStore = fixture.makeStore()
        let reopenedRepository = try fixture.makeRepository(store: reopenedStore)
        let next = await reopenedRepository.retainedReferenceInventoryPage(
            for: fixture.settingScope.identity,
            after: cursor,
            limit: 1
        )
        XCTAssertEqual(next.revision, first.revision)
        XCTAssertEqual(next.entries.count, 1)
        guard case .next = next.end else {
            return XCTFail("The stateless cursor must continue without a process-local scan cache.")
        }
        try await reopenedStore.close()
    }

    func testInventoryRejectsCursorFromADifferentStoreAtTheSameRevision() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let otherRoot = fixture.rootURL.appendingPathComponent("other", isDirectory: true)
        let artifact = try fixture.configurationArtifact()
        let (firstStore, firstRepository, _, _) = try makeInventoryRepository(fixture: fixture, scopes: [fixture.settingScope])
        _ = try await seedRetainedReferences(count: 2, artifact: artifact, scope: fixture.settingScope, repository: firstRepository)
        let first = await firstRepository.retainedReferenceInventoryPage(for: fixture.settingScope.identity, limit: 1)
        guard case .next(let cursor) = first.end else { return XCTFail("Missing first-store cursor.") }
        try await firstStore.close()

        let (secondStore, secondRepository, _, _) = try makeInventoryRepository(
            fixture: fixture, scopes: [fixture.settingScope], rootURL: otherRoot
        )
        _ = try await seedRetainedReferences(count: 2, artifact: artifact, scope: fixture.settingScope, repository: secondRepository)
        let second = await secondRepository.retainedReferenceInventoryPage(for: fixture.settingScope.identity, after: cursor, limit: 1)
        XCTAssertEqual(second.revision, first.revision)
        XCTAssertEqual(second.entries, [])
        XCTAssertEqual(second.end, .incomplete(.stale))
        try await secondStore.close()
    }

    func testInventoryCancellationReturnsNoEntriesOrTerminalCoverage() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let (store, repository, _, _) = try makeInventoryRepository(fixture: fixture, scopes: [fixture.settingScope])
        _ = try await seedRetainedReferences(
            count: 1, artifact: fixture.configurationArtifact(), scope: fixture.settingScope, repository: repository
        )
        let gate = ConfigurationCommitGate()
        let task = Task {
            await gate.waitUntilReleased()
            return await repository.retainedReferenceInventoryPage(for: fixture.settingScope.identity)
        }
        await gate.waitUntilParked()
        task.cancel()
        await gate.release()
        let page = await task.value
        XCTAssertEqual(page.entries, [])
        XCTAssertEqual(page.end, .incomplete(.cancelled))
        let after = await repository.retainedReferenceInventoryPage(for: fixture.settingScope.identity)
        XCTAssertEqual(after.entries.count, 1)
        try await store.close()
    }

    func testInventoryContinuesThroughAnEntireBatchOfOutsideScopeRecords() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let (store, repository, _, _) = try makeInventoryRepository(
            fixture: fixture, scopes: [fixture.settingScope, fixture.accountScope]
        )
        let count = ConfigurationRetainedReferenceInventoryPage.maximumPageSize + 1
        _ = try await seedRetainedReferences(
            count: count, artifact: fixture.configurationArtifact(), scope: fixture.accountScope, repository: repository
        )
        let initial = await repository.retainedReferenceInventoryPage(for: fixture.settingScope.identity)
        XCTAssertEqual(initial.entries, [])
        guard case .next(let cursor) = initial.end else { return XCTFail("An empty partial page must continue.") }
        XCTAssertEqual(cursor.scannedRecordCount, UInt64(count - 1))
        let next = await repository.retainedReferenceInventoryPage(for: fixture.settingScope.identity, after: cursor)
        XCTAssertEqual(next.revision, initial.revision)
        XCTAssertEqual(next.entries, [])
        guard case .complete(let coverage) = next.end else { return XCTFail("Continuation must examine the final row.") }
        XCTAssertEqual(coverage.scannedRecordCount, UInt64(count))
        XCTAssertEqual(coverage.retainedReferenceCount, 0)
        try await store.close()
    }

    func testUnknownImportSavePreservesRetentionAndResetDoesNotRemoveTheHold() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let (store, repository, _, authority) = try makeInventoryRepository(fixture: fixture, scopes: [fixture.settingScope])
        let plan = try await repository.importCandidate(fixture.configurationArtifact(), scope: fixture.settingScope)
        await store.armFaultForTesting(.unknownAfterSave)
        do {
            _ = try await repository.commit(plan)
            XCTFail("A lost save response must remain unknown.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.effectCertainty, .unknown)
        }
        let retained = await repository.retainedReferenceInventoryPage(for: fixture.settingScope.identity)
        XCTAssertEqual(retained.entries.map(\.reference.id), [plan.id])
        let storeRevision = try XCTUnwrap(retained.revision)
        let bindings = try await store.recoveryBindingSnapshot(schema: fixture.schema, expectedRevision: storeRevision)
        XCTAssertEqual(bindings.ownerBindings.count, 1, "The same save must persist the physical recovery binding.")
        let binding = try XCTUnwrap(bindings.ownerBindings.first)
        XCTAssertEqual(binding.holder, .configuration)
        XCTAssertEqual(binding.operation, retained.entries.first?.recordOperation)
        XCTAssertEqual(bindings.exactMappedIdentities, [binding.identity])
        let abandoned = await authority.abandonCount
        XCTAssertEqual(abandoned, 0)
        try await store.close()

        let reopened = fixture.makeStore()
        let restored = try fixture.makeRepository(store: reopened)
        let reconciled = try await restored.commit(plan)
        let reset = try await restored.preview(fixture.resetDraft(base: reconciled), expectedRevision: 1)
        let resetSnapshot = try await restored.commit(reset)
        XCTAssertEqual(resetSnapshot.setting(fixture.settingID)?.value, try SettingValue(string: "upstream"))
        let after = await restored.retainedReferenceInventoryPage(for: fixture.settingScope.identity)
        XCTAssertEqual(after.entries, retained.entries, "Reset changes preferences while keeping the original owner's hold intact.")
        let authorizationCount = await authority.authorizeCount
        XCTAssertEqual(authorizationCount, 1)
        try await reopened.close()
    }

    func testConcurrentInventoryContinuationCannotMixCommittedStoreRevisions() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let (store, repository, _, _) = try makeInventoryRepository(fixture: fixture, scopes: [fixture.settingScope])
        let artifact = try fixture.configurationArtifact()
        let ids = try await seedRetainedReferences(count: 2, artifact: artifact, scope: fixture.settingScope, repository: repository)
        let first = await repository.retainedReferenceInventoryPage(for: fixture.settingScope.identity, limit: 1)
        guard case .next(let cursor) = first.end else { return XCTFail("Expected a continuation.") }
        let writer = try fixture.makeRepository(store: store)
        let base = try await writer.snapshot(fixture.settingScope)
        let change = try await writer.preview(fixture.resetDraft(base: base), expectedRevision: base.revision.rawValue)

        async let write = writer.commit(change)
        async let read = repository.retainedReferenceInventoryPage(for: fixture.settingScope.identity, after: cursor, limit: 1)
        let (_, page) = try await (write, read)
        switch page.end {
        case .complete(let coverage):
            XCTAssertEqual(coverage.revision, cursor.revision)
            XCTAssertEqual(Set((first.entries + page.entries).map(\.reference.id)), Set(ids))
        case .incomplete(.stale):
            XCTAssertTrue(page.entries.isEmpty)
        default:
            XCTFail("The page must linearize before the writer or reject the stale continuation.")
        }
        let stale = await repository.retainedReferenceInventoryPage(for: fixture.settingScope.identity, after: cursor, limit: 1)
        XCTAssertEqual(stale.end, .incomplete(.stale))
        try await store.close()
    }

    func testRetainedReferenceInventoryReportsCorruptAndUnsupportedRecords() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let artifact = try fixture.configurationArtifact()
        let (store, repository, _, _) = try makeInventoryRepository(
            fixture: fixture,
            scopes: [fixture.settingScope]
        )
        let ids = try await seedRetainedReferences(
            count: 1,
            artifact: artifact,
            scope: fixture.settingScope,
            repository: repository
        )

        try await store.corruptRecordPayload(
            for: .configurationRetention(ids[0]),
            with: Data([0x00, 0xFF])
        )
        let corrupt = await repository.retainedReferenceInventoryPage(for: fixture.settingScope.identity)
        XCTAssertEqual(corrupt.entries, [])
        guard case .incomplete(.corrupt) = corrupt.end else {
            return XCTFail("Malformed retained-reference metadata must not become empty coverage.")
        }

        try await store.close()
        let unsupportedFixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: unsupportedFixture.rootURL) }
        let unsupportedArtifact = try unsupportedFixture.configurationArtifact()
        let (unsupportedStore, unsupportedRepository, _, _) = try makeInventoryRepository(
            fixture: unsupportedFixture,
            scopes: [unsupportedFixture.settingScope]
        )
        let unsupportedIDs = try await seedRetainedReferences(
            count: 1,
            artifact: unsupportedArtifact,
            scope: unsupportedFixture.settingScope,
            repository: unsupportedRepository
        )
        try await unsupportedStore.setRecordCodecVersion(for: .configurationRetention(unsupportedIDs[0]), to: 99)
        let unsupported = await unsupportedRepository.retainedReferenceInventoryPage(
            for: unsupportedFixture.settingScope.identity
        )
        XCTAssertEqual(unsupported.entries, [])
        guard case .incomplete(.unsupported) = unsupported.end else {
            return XCTFail("An unsupported retained-reference codec must remain incomplete.")
        }
        try await unsupportedStore.close()

        let unknownFixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: unknownFixture.rootURL) }
        let unknownArtifact = try unknownFixture.configurationArtifact()
        let (unknownStore, unknownRepository, _, _) = try makeInventoryRepository(
            fixture: unknownFixture,
            scopes: [unknownFixture.settingScope]
        )
        let unknownIDs = try await seedRetainedReferences(
            count: 1,
            artifact: unknownArtifact,
            scope: unknownFixture.settingScope,
            repository: unknownRepository
        )
        try await unknownStore.setRecordTypeCodeForTesting(
            for: .configurationRetention(unknownIDs[0]),
            to: 77
        )
        let unknown = await unknownRepository.retainedReferenceInventoryPage(
            for: unknownFixture.settingScope.identity
        )
        XCTAssertEqual(unknown.entries, [])
        guard case .incomplete(.unknown) = unknown.end else {
            return XCTFail("An unknown Configuration-owned record must not disappear from inventory.")
        }
        try await unknownStore.close()
    }

    func testRetainedReferenceInventoryIsScopeIsolatedAndMetadataOnly() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let artifact = try fixture.configurationArtifact()
        let (store, repository, reader, authority) = try makeInventoryRepository(
            fixture: fixture,
            scopes: [fixture.settingScope, fixture.accountScope]
        )
        let globalPlan = try await repository.importCandidate(artifact, scope: fixture.settingScope)
        _ = try await repository.commit(globalPlan)
        let accountPlan = try await repository.importCandidate(artifact, scope: fixture.accountScope)
        _ = try await repository.commit(accountPlan)
        let releaseCount = await reader.releaseCount
        let approvalCount = await authority.authorizeCount

        let global = await repository.retainedReferenceInventoryPage(for: fixture.settingScope.identity)
        let account = await repository.retainedReferenceInventoryPage(for: fixture.accountScope.identity)
        XCTAssertEqual(global.entries.count, 1)
        XCTAssertEqual(global.entries.first?.reference.scope, fixture.settingScope.identity)
        guard case .complete = global.end else {
            return XCTFail("One retained reference must produce complete single-page scope coverage.")
        }
        XCTAssertEqual(account.entries.count, 1)
        XCTAssertEqual(account.entries.first?.reference.scope, fixture.accountScope.identity)
        guard case .complete = account.end else {
            return XCTFail("One retained reference must produce complete single-page account coverage.")
        }
        let releaseCountAfterInventory = await reader.releaseCount
        let approvalCountAfterInventory = await authority.authorizeCount
        XCTAssertEqual(releaseCountAfterInventory, releaseCount)
        XCTAssertEqual(approvalCountAfterInventory, approvalCount)
        XCTAssertEqual(global.entries.first?.originalArtifactAvailability, .notVerifiedByConfiguration)
        XCTAssertEqual(account.entries.first?.originalArtifactAvailability, .notVerifiedByConfiguration)
        let entryDescription = String(describing: global.entries[0])
        XCTAssertFalse(entryDescription.contains(artifact.storageReferenceID.uuidString))
        XCTAssertFalse(entryDescription.contains(String(repeating: "2a", count: 32)))
        try await store.close()
    }

    func testRetainedReferenceInventoryRejectsOversizedMetadata() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let artifact = try fixture.configurationArtifact()
        let (store, repository, _, _) = try makeInventoryRepository(
            fixture: fixture,
            scopes: [fixture.settingScope]
        )
        let ids = try await seedRetainedReferences(
            count: 1,
            artifact: artifact,
            scope: fixture.settingScope,
            repository: repository
        )
        try await store.corruptRecordPayload(
            for: .configurationRetention(ids[0]),
            with: Data(repeating: 0, count: PrivateStore.maximumEncodedRecordBytes + 1)
        )
        let page = await repository.retainedReferenceInventoryPage(for: fixture.settingScope.identity)
        XCTAssertEqual(page.entries, [])
        guard case .incomplete(.corrupt) = page.end else {
            return XCTFail("Oversized metadata must be rejected rather than materialized as a valid record.")
        }
        try await store.close()
    }

    func testRejectedFenceAfterApprovalReleasesLeaseAndAbandonsApproval() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let fence = ConfigurationGenerationFenceCoordinator(
            initial: [fixture.settingScope.identity: fixture.generations],
            clock: fixture.clock
        )
        let digest = try SHA256Digest(bytes: Data(repeating: 0x33, count: 32))
        let artifact = try ArtifactRef(
            id: ArtifactID(digest: ArtifactContentDigest(digest: digest), kind: ArtifactKindID(rawValue: "cfg")),
            byteCount: 32,
            storageReferenceID: fixture.id(51)
        )
        let reader = ImportArtifactReader(artifact: artifact, settingID: fixture.settingID, clock: fixture.clock)
        let authority = ImportRetentionAuthority(clock: fixture.clock, onAuthorize: {
            try await fence.replace(
                ContextGenerations(account: AccountGeneration(rawValue: 2)),
                for: fixture.settingScope.identity
            )
        })
        let repository = ConfigurationRepository(
            store: store,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: { scope in try await fence.currentGenerations(for: scope.identity) },
            clock: fixture.clock,
            generationFence: fence,
            artifactReader: reader,
            retentionAuthority: authority
        )
        let plan = try await repository.importCandidate(artifact, scope: fixture.settingScope)
        do {
            _ = try await repository.commit(plan)
            XCTFail("A generation replacement before fenced admission must reject the write.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let releaseCount = await reader.releaseCount
        let authorizationCount = await authority.authorizeCount
        let abandonCount = await authority.abandonCount
        XCTAssertEqual(releaseCount, 2)
        XCTAssertEqual(authorizationCount, 1)
        XCTAssertEqual(abandonCount, 1)
        let committed = try await store.configurationCommit(
            snapshotID: plan.proposedSnapshotID,
            scope: fixture.settingScope,
            generations: fixture.generations,
            schema: fixture.schema
        )
        XCTAssertNil(committed)
        try await store.close()
    }

    func testPostCommitLeaseCleanupFailureIsUnknownAndDurableRetryReconciles() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let fence = ConfigurationGenerationFenceCoordinator(
            initial: [fixture.settingScope.identity: fixture.generations],
            clock: fixture.clock
        )
        let digest = try SHA256Digest(bytes: Data(repeating: 0x34, count: 32))
        let artifact = try ArtifactRef(
            id: ArtifactID(digest: ArtifactContentDigest(digest: digest), kind: ArtifactKindID(rawValue: "cfg")),
            byteCount: 32,
            storageReferenceID: fixture.id(52)
        )
        let reader = ImportArtifactReader(artifact: artifact, settingID: fixture.settingID, clock: fixture.clock)
        let authority = ImportRetentionAuthority(clock: fixture.clock)
        let repository = ConfigurationRepository(
            store: store,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: { scope in try await fence.currentGenerations(for: scope.identity) },
            clock: fixture.clock,
            generationFence: fence,
            artifactReader: reader,
            retentionAuthority: authority
        )
        let plan = try await repository.importCandidate(artifact, scope: fixture.settingScope)
        await reader.failNextRelease()
        do {
            _ = try await repository.commit(plan)
            XCTFail("A committed import with unresolved lease cleanup must be reported as uncertain.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unknownOutcome)
            XCTAssertEqual(failure.effectCertainty, .unknown)
        }
        let releasesAfterFailure = await reader.releaseCount
        let authorizationsAfterFailure = await authority.authorizeCount
        let abandonmentsAfterFailure = await authority.abandonCount
        XCTAssertEqual(releasesAfterFailure, 2)
        XCTAssertEqual(authorizationsAfterFailure, 1)
        XCTAssertEqual(abandonmentsAfterFailure, 0)

        let reconciled = try await repository.commit(plan)
        XCTAssertEqual(reconciled.revision.rawValue, 1)
        XCTAssertEqual(reconciled.setting(fixture.settingID)?.value, try SettingValue(string: "imported"))
        let releaseCountAfterRetry = await reader.releaseCount
        XCTAssertEqual(releaseCountAfterRetry, 2, "Reconciliation must not reacquire or replay cleanup.")
        try await store.close()
    }

    func testDurableConfigurationSnapshotPublishesBeforePostCommitCleanupCompletes() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let digest = try SHA256Digest(bytes: Data(repeating: 0x54, count: 32))
        let artifact = try ArtifactRef(
            id: ArtifactID(digest: ArtifactContentDigest(digest: digest), kind: ArtifactKindID(rawValue: "cfg")),
            byteCount: 32,
            storageReferenceID: fixture.id(53)
        )
        let reader = ImportArtifactReader(artifact: artifact, settingID: fixture.settingID, clock: fixture.clock)
        let authority = ImportRetentionAuthority(clock: fixture.clock)
        let fence = ConfigurationGenerationFenceCoordinator(
            initial: [fixture.settingScope.identity: fixture.generations], clock: fixture.clock
        )
        let repository = ConfigurationRepository(
            store: store,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: { scope in try await fence.currentGenerations(for: scope.identity) },
            clock: fixture.clock,
            generationFence: fence,
            artifactReader: reader,
            retentionAuthority: authority
        )
        let current = try await repository.snapshot(fixture.settingScope)
        let stream = try await repository.observeSnapshots(fixture.settingScope)
        let initialDelivery = expectation(description: "Current snapshot is delivered")
        let changedDelivery = expectation(description: "Committed snapshot is published before cleanup")
        let capture = ConfigurationSnapshotCapture()
        let listener = Task { @MainActor in
            var updates = stream.makeAsyncIterator()
            do {
                if let initial = try await updates.next() {
                    await capture.append(initial)
                    initialDelivery.fulfill()
                }
                if let changed = try await updates.next() {
                    await capture.append(changed)
                    changedDelivery.fulfill()
                }
            } catch {
                // The assertion below reports a missing committed snapshot.
            }
        }
        await fulfillment(of: [initialDelivery], timeout: 1.0)
        let initial = await capture.snapshot(at: 0)
        XCTAssertEqual(initial, current)
        let plan = try await repository.importCandidate(artifact, scope: fixture.settingScope)
        let cleanupGate = ConfigurationCommitGate()
        await reader.pauseNextRelease(at: cleanupGate)
        await reader.failNextRelease()
        let commit = Task { try await repository.commit(plan) }

        await cleanupGate.waitUntilParked()
        await fulfillment(of: [changedDelivery], timeout: 1.0)
        let published = await capture.snapshot(at: 1)
        XCTAssertEqual(published?.revision.rawValue, current.revision.rawValue + 1)
        XCTAssertEqual(published?.setting(fixture.settingID)?.value, try SettingValue(string: "imported"))
        await cleanupGate.release()

        try await expectFailure(.unknownOutcome) { _ = try await commit.value }
        let durable = try await store.readLatestConfiguration(
            scope: fixture.settingScope, generations: fixture.generations, schema: fixture.schema
        )
        XCTAssertEqual(durable, published)
        listener.cancel()
        await listener.value
        XCTAssertNotNil(published, "The confirmed durable revision must publish before post-commit cleanup")
        try await store.close()
    }

    func testGenerationFenceRefusesReplacementDuringExclusiveMutation() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        let fence = ConfigurationGenerationFenceCoordinator(
            initial: [fixture.settingScope.identity: fixture.generations],
            clock: fixture.clock
        )
        let operation = OperationIdentity(
            operationID: fixture.operationID,
            attemptID: AttemptID(rawValue: fixture.id(42))
        )
        let deadline = try MonotonicDeadline.after(nanoseconds: 1_000_000_000, using: fixture.clock)
        let receipt = try await fence.withExclusiveMutation(
            scope: fixture.settingScope.identity,
            expected: fixture.generations,
            operation: operation,
            deadline: deadline
        ) {
            do {
                try await fence.replace(
                    ContextGenerations(account: AccountGeneration(rawValue: 2)),
                    for: fixture.settingScope.identity
                )
                XCTFail("Generation replacement must be fenced while a mutation is active.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .staleGeneration)
            }
            let expectedRevision = try StoreRevision(
                schemaID: fixture.schema.id,
                schemaVersion: fixture.schema.version,
                scope: fixture.settingScope.identity,
                generations: fixture.generations,
                value: 0
            )
            let batch = OwnerMutationBatch.ownerChanges(
                try OwnerMutationPlan(
                    id: UUID(),
                    owner: .configuration,
                    operation: operation,
                    scope: fixture.settingScope.identity,
                    generations: fixture.generations,
                    deadline: deadline,
                    mutations: [.upsert(.configuration(try ConfigSnapshot(
                        id: ConfigSnapshotID(
                            scope: fixture.settingScope.identity,
                            schemaVersion: 1,
                            revision: ConfigurationRevision(rawValue: 1)
                        ),
                        scope: fixture.settingScope,
                        settings: []
                    )))]
                )
            )
            return try CommitReceipt(
                batch: batch,
                expectedRevision: expectedRevision,
                resultingRevision: try expectedRevision.successor(),
                disposition: .committed
            )
        }
        XCTAssertEqual(receipt.certainty, EffectCertainty.confirmed)
        let current = try await fence.currentGenerations(for: fixture.settingScope.identity)
        XCTAssertEqual(current, fixture.generations)
    }

    func testPendingTransitionSurvivesRestartAndFencesGlobalAccountAndProviderWrites() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let first = fixture.makeStore()
        let repository = try fixture.makeRepository(store: first)
        let global = try await repository.snapshot(fixture.settingScope)
        let account = try await repository.snapshot(fixture.accountScope)
        let providerScope = try SettingScope(
            identity: fixture.accountScope.identity, providerID: ProviderID(rawValue: "fixture-provider")
        )
        let provider = try await repository.snapshot(providerScope)
        var plans: [ChangePlan] = []
        for snapshot in [global, account, provider] {
            plans.append(try await repository.preview(
                fixture.draft(base: snapshot, value: "blocked", scope: snapshot.scope), expectedRevision: 0
            ))
        }
        let checkpoint = try await first.configurationGenerationCheckpoint()
        let intent = try fixture.generationIntent(at: checkpoint)
        let authority = try SyntheticGenerationAuthority.unstarted(intent)
        let token = try await first.registerConfigurationGenerationAuthority(authority)
        let prepared = try await first.beginConfigurationGenerationTransition(
            intent, registrationToken: token, deadline: fixture.generationDeadline
        )
        for plan in plans {
            try await expectFailure(.unavailable) { try await repository.commit(plan) }
        }
        try await first.close()

        let reopened = fixture.makeStore()
        let restored = try fixture.makeRepository(store: reopened)
        _ = try await restored.snapshot(fixture.settingScope)
        let afterRestart = try await reopened.configurationGenerationCheckpoint()
        XCTAssertEqual(afterRestart.state.pending?.phase, .pending)
        XCTAssertEqual(afterRestart.state.pending?.intent, intent)
        try await expectFailure(.unavailable) { try await reopened.dispatchConfigurationGenerationTransition(prepared) }
        try await expectFailure(.unavailable) {
            try await reopened.reconcileConfigurationGenerationTransition(intent, registrationToken: token)
        }
        for plan in plans {
            try await expectFailure(.unavailable) { try await restored.commit(plan) }
        }

        let replacement = SyntheticGenerationAuthority(
            registration: fixture.replacement(for: intent, instance: 41), evidence: .partial
        )
        let currentToken = try await reopened.registerConfigurationGenerationAuthority(replacement)
        try await expectFailure(.unavailable) {
            try await reopened.reconcileConfigurationGenerationTransition(intent, registrationToken: currentToken)
        }
        await replacement.set(.unknown)
        try await expectFailure(.unknownOutcome) {
            try await reopened.reconcileConfigurationGenerationTransition(intent, registrationToken: currentToken)
        }
        await replacement.set(.notStarted(
            intentDigest: String(repeating: "1", count: 64), state: intent.previous, observationDigest: fixture.ownerDigest
        ))
        try await expectFailure(.staleGeneration) {
            try await reopened.reconcileConfigurationGenerationTransition(intent, registrationToken: currentToken)
        }
        let stillPending = try await reopened.configurationGenerationCheckpoint()
        XCTAssertEqual(stillPending.state, afterRestart.state)
        XCTAssertEqual(stillPending.storeRevision, afterRestart.storeRevision)
        await replacement.set(try fixture.unstarted(intent))
        let aborted = try await reopened.reconcileConfigurationGenerationTransition(intent, registrationToken: currentToken)
        XCTAssertEqual(aborted.intent, intent)
        XCTAssertNil(aborted.ownerCommit)
        let retry = try await reopened.reconcileConfigurationGenerationTransition(intent, registrationToken: currentToken)
        XCTAssertEqual(retry, aborted)
        let saved = try await restored.commit(plans[0])
        XCTAssertEqual(saved.revision.rawValue, 1)
        try await reopened.close()
    }

    func testDispatchedUnknownOwnerCommitRequiresExactReadbackAfterRestart() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let initial = try await repository.snapshot(fixture.settingScope)
        let initialPlan = try await repository.preview(
            fixture.draft(base: initial, value: "last-good"), expectedRevision: 0
        )
        let lastGood = try await repository.commit(initialPlan)
        let nextPlan = try await repository.preview(
            fixture.draft(base: lastGood, value: "after-recovery"), expectedRevision: 1
        )
        let checkpoint = try await store.configurationGenerationCheckpoint()
        let intent = try fixture.generationIntent(at: checkpoint)
        let owner = try SyntheticGenerationAuthority.unstarted(intent)
        let token = try await store.registerConfigurationGenerationAuthority(owner)
        let prepared = try await store.beginConfigurationGenerationTransition(
            intent, registrationToken: token, deadline: fixture.generationDeadline
        )
        let dispatched = try await store.dispatchConfigurationGenerationTransition(prepared)
        try await expectFailure(.staleGeneration) { try await store.dispatchConfigurationGenerationTransition(prepared) }
        try await expectFailure(.staleGeneration) {
            try await store.reconcileConfigurationGenerationTransition(intent, registrationToken: token)
        }
        let batch = try fixture.generationBatch(for: intent)
        let ownerRevision = try await store.revision(for: batch.scope, generations: batch.generations)
        try await expectFailure(.userRejected) { try await store.commit(batch, expectedRevision: ownerRevision) }
        await store.armFaultForTesting(.unknownAfterSave)
        let ownerResult = try await store.commitConfigurationGenerationOwner(
            batch, expectedRevision: ownerRevision, dispatch: dispatched
        )
        XCTAssertEqual(ownerResult.certainty, .unknown)
        try await store.markConfigurationGenerationUnknown(intent, registrationToken: token)
        try await expectFailure(.unavailable) { try await repository.commit(nextPlan) }
        let oldReceipt = try await repository.commit(initialPlan)
        XCTAssertEqual(oldReceipt, lastGood)
        try await store.close()

        let reopened = fixture.makeStore()
        let restored = try fixture.makeRepository(store: reopened)
        let restoredBefore = try await restored.snapshot(fixture.settingScope)
        XCTAssertEqual(restoredBefore, lastGood)
        let interrupted = try await reopened.configurationGenerationCheckpoint()
        let witness = try XCTUnwrap(interrupted.state.pending?.ownerCommit)
        XCTAssertEqual(interrupted.state.pending?.phase, .unknown)
        XCTAssertEqual(witness.batchID, batch.batchID)
        XCTAssertEqual(witness.scopedRevision, ownerRevision.value + 1)
        let accountID = try XCTUnwrap(intent.proposed.scope.accountID)
        let stored = try await reopened.read(
            owner: .accounts, key: .account(accountID), scope: batch.scope, generations: batch.generations
        )
        guard case .account(let record) = stored else { return XCTFail("The owner batch must be durable before reconciliation.") }
        XCTAssertEqual(record.reference.revision.rawValue, intent.proposed.ownerRevision)

        let stranger = SyntheticGenerationAuthority(
            registration: ConfigurationGenerationRegistration(owner: .accounts, authorityID: fixture.id(43), instanceID: fixture.id(44)),
            evidence: .unavailable
        )
        let wrongToken = try await reopened.registerConfigurationGenerationAuthority(stranger)
        try await expectFailure(.userRejected) {
            try await reopened.reconcileConfigurationGenerationTransition(intent, registrationToken: wrongToken)
        }
        let replacement = SyntheticGenerationAuthority(
            registration: fixture.replacement(for: intent, instance: 45), evidence: .unavailable
        )
        let newToken = try await reopened.registerConfigurationGenerationAuthority(replacement)
        try await expectFailure(.unavailable) {
            try await reopened.commitConfigurationGenerationOwner(batch, expectedRevision: ownerRevision, dispatch: dispatched)
        }
        try await expectFailure(.unavailable) {
            try await reopened.reconcileConfigurationGenerationTransition(intent, registrationToken: newToken)
        }
        let wrongAttempt = try fixture.generationIntent(at: checkpoint, attempt: 50)
        try await expectFailure(.staleGeneration) {
            try await reopened.reconcileConfigurationGenerationTransition(wrongAttempt, registrationToken: newToken)
        }
        let wrongRevision = ConfigurationGenerationCommitWitness(
            batchID: witness.batchID, scope: witness.scope, generations: witness.generations,
            scopedRevision: witness.scopedRevision + 1, storeRevision: witness.storeRevision,
            mutationDigest: witness.mutationDigest
        )
        for evidence in [
            try fixture.committed(intent, witness: witness, state: intent.previous),
            try fixture.committed(intent, witness: wrongRevision),
            try fixture.committed(wrongAttempt, witness: witness),
            .committed(intentDigest: String(repeating: "b", count: 64), state: intent.proposed,
                       witness: witness, observationDigest: fixture.ownerDigest)
        ] {
            await replacement.set(evidence)
            try await expectFailure(.staleGeneration) {
                try await reopened.reconcileConfigurationGenerationTransition(intent, registrationToken: newToken)
            }
        }
        let stillUnknown = try await reopened.configurationGenerationCheckpoint()
        XCTAssertEqual(stillUnknown.state, interrupted.state)
        XCTAssertEqual(stillUnknown.storeRevision, interrupted.storeRevision)

        await replacement.set(try fixture.committed(intent, witness: witness))
        await reopened.armFaultForTesting(.saveFailedBeforeCommit)
        try await expectFailure(.persistenceFailure) {
            try await reopened.reconcileConfigurationGenerationTransition(intent, registrationToken: newToken)
        }
        let afterFailedSave = try await reopened.configurationGenerationCheckpoint()
        XCTAssertEqual(afterFailedSave.state, stillUnknown.state)
        XCTAssertEqual(afterFailedSave.storeRevision, stillUnknown.storeRevision)
        try await expectFailure(.unavailable) { try await restored.commit(nextPlan) }

        await reopened.armFaultForTesting(.unknownAfterSave)
        try await expectFailure(.unknownOutcome) {
            try await reopened.reconcileConfigurationGenerationTransition(intent, registrationToken: newToken)
        }
        let completed = try await reopened.configurationGenerationCheckpoint()
        XCTAssertNil(completed.state.pending)
        let receipt = try await reopened.reconcileConfigurationGenerationTransition(intent, registrationToken: newToken)
        let readOnly = try await reopened.configurationGenerationCheckpoint()
        XCTAssertEqual(receipt.ownerCommit, witness)
        XCTAssertEqual(readOnly.storeRevision, completed.storeRevision)
        await replacement.set(.unavailable)
        try await expectFailure(.unavailable) { try await restored.commit(nextPlan) }
        try await reopened.close()

        let finalStore = fixture.makeStore()
        let finalRepository = try fixture.makeRepository(store: finalStore)
        let beforeAuthority = try await finalRepository.snapshot(fixture.settingScope)
        XCTAssertEqual(beforeAuthority, lastGood)
        try await expectFailure(.unavailable) { try await finalRepository.commit(nextPlan) }
        let finalOwner = SyntheticGenerationAuthority(
            registration: fixture.replacement(for: intent, instance: 46), evidence: try fixture.committed(intent, witness: witness)
        )
        let finalToken = try await finalStore.registerConfigurationGenerationAuthority(finalOwner)
        let exact = try await finalStore.reconcileConfigurationGenerationTransition(intent, registrationToken: finalToken)
        XCTAssertEqual(exact, receipt)
        let saved = try await finalRepository.commit(nextPlan)
        XCTAssertEqual(saved.revision.rawValue, 2)

        let account = try await finalRepository.snapshot(fixture.accountScope)
        let stalePlan = try await finalRepository.preview(
            fixture.draft(base: account, value: "stale-context", scope: fixture.accountScope), expectedRevision: 0
        )
        try await expectFailure(.staleGeneration) { try await finalRepository.commit(stalePlan) }

        let currentGenerations = intent.proposed.generations
        let currentFence = ConfigurationGenerationFenceCoordinator(
            initial: [fixture.accountScope.identity: currentGenerations], clock: fixture.clock
        )
        let currentRepository = ConfigurationRepository(
            store: finalStore, schema: fixture.schema, settingSchema: fixture.settingSchema,
            currentGenerations: currentGenerations, clock: fixture.clock, generationFence: currentFence
        )
        let freshPlan = try await currentRepository.preview(
            fixture.draft(base: account, value: "current-context", scope: fixture.accountScope, generations: currentGenerations),
            expectedRevision: 0
        )
        let accepted = try await currentRepository.commit(freshPlan)
        XCTAssertEqual(accepted.revision.rawValue, 1)

        let advanced = try await finalStore.configurationGenerationCheckpoint()
        let replay = try fixture.generationIntent(
            at: advanced, registration: finalOwner.registration, previous: intent.proposed, attempt: 40
        )
        await finalOwner.set(try fixture.unstarted(replay))
        try await expectFailure(.staleGeneration) {
            try await finalStore.beginConfigurationGenerationTransition(
                replay, registrationToken: finalToken, deadline: fixture.generationDeadline
            )
        }
        try await expectFailure(.staleGeneration) {
            try await finalStore.reconcileConfigurationGenerationTransition(replay, registrationToken: finalToken)
        }
        let finalCheckpoint = try await finalStore.configurationGenerationCheckpoint()
        XCTAssertEqual(finalCheckpoint.state, advanced.state)
        XCTAssertEqual(finalCheckpoint.storeRevision, advanced.storeRevision)
        try await finalStore.close()
    }

    func testConcurrentBeginAndConfigurationCommitUseTheSameWriterInBothOrders() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let initial = try await repository.snapshot(fixture.settingScope)
        let plan = try await repository.preview(fixture.draft(base: initial, value: "winning-commit"), expectedRevision: 0)
        let checkpoint = try await store.configurationGenerationCheckpoint()
        let intent = try fixture.generationIntent(at: checkpoint)
        let beginGate = ConfigurationCommitGate()
        let authority = try SyntheticGenerationAuthority.unstarted(intent, gate: beginGate)
        let token = try await store.registerConfigurationGenerationAuthority(authority)
        let interrupted = Task {
            try await store.beginConfigurationGenerationTransition(intent, registrationToken: token, deadline: fixture.generationDeadline)
        }
        await beginGate.waitUntilParked()
        let committed = try await repository.commit(plan)
        await beginGate.release()
        try await expectFailure(.staleGeneration) { try await interrupted.value }
        let afterFirstOrder = try await store.configurationGenerationCheckpoint()
        XCTAssertNil(afterFirstOrder.state.pending)

        let secondGate = ConfigurationCommitGate()
        let fence = ConfigurationGenerationFenceCoordinator(
            initial: [fixture.settingScope.identity: fixture.generations], clock: fixture.clock
        )
        let secondRepository = ConfigurationRepository(
            store: store, schema: fixture.schema, settingSchema: fixture.settingSchema, currentGenerations: fixture.generations,
            clock: fixture.clock, generationFence: InterleavingConfigurationFence(base: fence) { await secondGate.waitUntilReleased() }
        )
        let second = try await secondRepository.preview(fixture.draft(base: committed, value: "stale-commit"), expectedRevision: 1)
        let losingWrite = Task { try await secondRepository.commit(second) }
        await secondGate.waitUntilParked()
        let next = try fixture.generationIntent(at: afterFirstOrder, attempt: 51)
        await authority.set(try fixture.unstarted(next))
        _ = try await store.beginConfigurationGenerationTransition(next, registrationToken: token, deadline: fixture.generationDeadline)
        await secondGate.release()
        try await expectFailure(.staleGeneration) { try await losingWrite.value }
        try await expectFailure(.unavailable) { try await repository.commit(second) }
        let preserved = try await repository.snapshot(fixture.settingScope)
        XCTAssertEqual(preserved, committed)
        let afterSecondOrder = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(afterSecondOrder.state.pending?.intent, next)
        try await store.close()
    }

    func testAccountGenerationAdmissionRejectsRegressionForSameAccountIdentity() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        _ = try await repository.snapshot(fixture.settingScope)
        let initialCheckpoint = try await store.configurationGenerationCheckpoint()
        let accepted = try fixture.generationIntent(at: initialCheckpoint, attempt: 44)
        let authority = try SyntheticGenerationAuthority.unstarted(accepted)
        let token = try await store.registerConfigurationGenerationAuthority(authority)
        let preparation = try await store.beginConfigurationGenerationTransition(
            accepted, registrationToken: token, deadline: fixture.generationDeadline
        )
        let dispatch = try await store.dispatchConfigurationGenerationTransition(preparation)
        let batch = try fixture.generationBatch(for: accepted)
        let ownerRevision = try await store.revision(for: batch.scope, generations: batch.generations)
        _ = try await store.commitConfigurationGenerationOwner(batch, expectedRevision: ownerRevision, dispatch: dispatch)
        let pending = try await store.configurationGenerationCheckpoint()
        let witness = try XCTUnwrap(pending.state.pending?.ownerCommit)
        await authority.set(try fixture.committed(accepted, witness: witness))
        _ = try await store.reconcileConfigurationGenerationTransition(accepted, registrationToken: token)

        let checkpoint = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(checkpoint.committedReceipts.first?.intent.proposed, accepted.proposed)
        let regressed = ConfigurationGenerationIntent(
            schemaID: accepted.schemaID,
            writerVersion: accepted.writerVersion,
            registration: accepted.registration,
            operation: OperationIdentity(
                operationID: fixture.operationID,
                attemptID: AttemptID(fixture.id(45))
            ),
            previous: accepted.proposed,
            proposed: ConfigurationGenerationOwnerState(
                scope: accepted.proposed.scope,
                generations: ContextGenerations(account: AccountGeneration(rawValue: 1)),
                ownerRevision: accepted.proposed.ownerRevision + 1
            ),
            expectedStoreRevision: checkpoint.storeRevision.value,
            expectedAdmissionRevision: checkpoint.state.admissionRevision
        )
        await authority.set(try fixture.unstarted(regressed))

        try await expectFailure(.invalidInput) {
            try await store.beginConfigurationGenerationTransition(
                regressed, registrationToken: token, deadline: fixture.generationDeadline
            )
        }

        let after = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(after.state, checkpoint.state)
        XCTAssertEqual(after.storeRevision, checkpoint.storeRevision)

        let independentAccount = try Scope(
            installationID: fixture.installationID,
            accountID: AccountID(rawValue: fixture.id(46))
        )
        let independent = ConfigurationGenerationIntent(
            schemaID: accepted.schemaID,
            writerVersion: accepted.writerVersion,
            registration: accepted.registration,
            operation: OperationIdentity(
                operationID: fixture.operationID,
                attemptID: AttemptID(fixture.id(47))
            ),
            previous: accepted.proposed,
            proposed: ConfigurationGenerationOwnerState(
                scope: independentAccount,
                generations: ContextGenerations(account: AccountGeneration(rawValue: 1)),
                ownerRevision: accepted.proposed.ownerRevision + 1
            ),
            expectedStoreRevision: checkpoint.storeRevision.value,
            expectedAdmissionRevision: checkpoint.state.admissionRevision
        )
        await authority.set(try fixture.unstarted(independent))
        let independentPreparation = try await store.beginConfigurationGenerationTransition(
            independent, registrationToken: token, deadline: fixture.generationDeadline
        )
        XCTAssertEqual(independentPreparation.intent, independent)
        _ = try await store.reconcileConfigurationGenerationTransition(independent, registrationToken: token)
        try await store.close()
    }

    func testAccountGenerationAdmissionRejectsRetiredGenerationAfterCommittedAccountSwitchAndReopen() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        _ = try await repository.snapshot(fixture.settingScope)

        let accountA = AccountID(rawValue: fixture.id(50))
        let accountB = AccountID(rawValue: fixture.id(51))
        let scopeA = try Scope(installationID: fixture.installationID, accountID: accountA)
        let scopeB = try Scope(installationID: fixture.installationID, accountID: accountB)
        let a7 = ConfigurationGenerationOwnerState(
            scope: scopeA, generations: ContextGenerations(account: AccountGeneration(rawValue: 7)), ownerRevision: 7
        )
        let a8 = ConfigurationGenerationOwnerState(
            scope: scopeA, generations: ContextGenerations(account: AccountGeneration(rawValue: 8)), ownerRevision: 8
        )
        let b1 = ConfigurationGenerationOwnerState(
            scope: scopeB, generations: ContextGenerations(account: AccountGeneration(rawValue: 1)), ownerRevision: 9
        )
        let registration = ConfigurationGenerationRegistration(
            owner: .accounts, authorityID: fixture.id(70), instanceID: fixture.id(72)
        )
        func intent(
            _ previous: ConfigurationGenerationOwnerState,
            _ proposed: ConfigurationGenerationOwnerState,
            _ checkpoint: ConfigurationGenerationCheckpoint,
            attempt: UInt8
        ) -> ConfigurationGenerationIntent {
            ConfigurationGenerationIntent(
                schemaID: fixture.schema.id.rawValue,
                writerVersion: fixture.schema.version,
                registration: registration,
                operation: OperationIdentity(
                    operationID: fixture.operationID,
                    attemptID: AttemptID(fixture.id(attempt))
                ),
                previous: previous,
                proposed: proposed,
                expectedStoreRevision: checkpoint.storeRevision.value,
                expectedAdmissionRevision: checkpoint.state.admissionRevision
            )
        }

        let initial = try await store.configurationGenerationCheckpoint()
        let establishA8 = intent(a7, a8, initial, attempt: 77)
        let authority = try SyntheticGenerationAuthority.unstarted(establishA8)
        let originalToken = try await store.registerConfigurationGenerationAuthority(authority)
        try await commitGenerationTransition(
            fixture: fixture, store: store, intent: establishA8, authority: authority, token: originalToken
        )

        let afterA8 = try await store.configurationGenerationCheckpoint()
        let switchToB1 = intent(a8, b1, afterA8, attempt: 78)
        try await commitGenerationTransition(
            fixture: fixture, store: store, intent: switchToB1, authority: authority, token: originalToken
        )
        let afterB1 = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(afterB1.committedReceipts.first?.intent.proposed, b1)
        try await store.close()

        let reopened = fixture.makeStore()
        let reopenedRepository = try fixture.makeRepository(store: reopened)
        _ = try await reopenedRepository.snapshot(fixture.settingScope)
        let reopenedCheckpoint = try await reopened.configurationGenerationCheckpoint()
        XCTAssertEqual(reopenedCheckpoint.committedReceipts.first?.intent.proposed, b1)

        let regressedA7 = ConfigurationGenerationOwnerState(
            scope: scopeA, generations: ContextGenerations(account: AccountGeneration(rawValue: 7)), ownerRevision: 10
        )
        let staleReturn = intent(b1, regressedA7, reopenedCheckpoint, attempt: 79)
        let replacement = try SyntheticGenerationAuthority.unstarted(staleReturn)
        let replacementToken = try await reopened.registerConfigurationGenerationAuthority(replacement)
        try await expectFailure(.staleGeneration) {
            try await reopened.beginConfigurationGenerationTransition(
                staleReturn, registrationToken: replacementToken, deadline: fixture.generationDeadline
            )
        }

        let afterRejectedReturn = try await reopened.configurationGenerationCheckpoint()
        XCTAssertEqual(afterRejectedReturn.state, reopenedCheckpoint.state)
        XCTAssertEqual(afterRejectedReturn.storeRevision, reopenedCheckpoint.storeRevision)
        XCTAssertNil(afterRejectedReturn.state.pending)
        try await reopened.close()
    }

    func testAccountGenerationLineageAllowsNonRegressingReentryAndKeepsAccountsIndependent() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        _ = try await repository.snapshot(fixture.settingScope)

        let accountA = AccountID(rawValue: fixture.id(52))
        let accountB = AccountID(rawValue: fixture.id(53))
        let scopeA = try Scope(installationID: fixture.installationID, accountID: accountA)
        let scopeB = try Scope(installationID: fixture.installationID, accountID: accountB)
        let a7 = ConfigurationGenerationOwnerState(
            scope: scopeA, generations: ContextGenerations(account: AccountGeneration(rawValue: 7)), ownerRevision: 7
        )
        let a8 = ConfigurationGenerationOwnerState(
            scope: scopeA, generations: ContextGenerations(account: AccountGeneration(rawValue: 8)), ownerRevision: 8
        )
        let b1 = ConfigurationGenerationOwnerState(
            scope: scopeB, generations: ContextGenerations(account: AccountGeneration(rawValue: 1)), ownerRevision: 9
        )
        let a8Return = ConfigurationGenerationOwnerState(
            scope: scopeA, generations: ContextGenerations(account: AccountGeneration(rawValue: 8)), ownerRevision: 10
        )
        let a9 = ConfigurationGenerationOwnerState(
            scope: scopeA, generations: ContextGenerations(account: AccountGeneration(rawValue: 9)), ownerRevision: 11
        )
        let accountC = AccountID(rawValue: fixture.id(55))
        let scopeC = try Scope(installationID: fixture.installationID, accountID: accountC)
        let c1 = ConfigurationGenerationOwnerState(
            scope: scopeC, generations: ContextGenerations(account: AccountGeneration(rawValue: 1)), ownerRevision: 12
        )
        let registration = ConfigurationGenerationRegistration(
            owner: .accounts, authorityID: fixture.id(71), instanceID: fixture.id(73)
        )
        func intent(
            _ previous: ConfigurationGenerationOwnerState,
            _ proposed: ConfigurationGenerationOwnerState,
            _ checkpoint: ConfigurationGenerationCheckpoint,
            attempt: UInt8
        ) -> ConfigurationGenerationIntent {
            ConfigurationGenerationIntent(
                schemaID: fixture.schema.id.rawValue,
                writerVersion: fixture.schema.version,
                registration: registration,
                operation: OperationIdentity(
                    operationID: fixture.operationID,
                    attemptID: AttemptID(fixture.id(attempt))
                ),
                previous: previous,
                proposed: proposed,
                expectedStoreRevision: checkpoint.storeRevision.value,
                expectedAdmissionRevision: checkpoint.state.admissionRevision
            )
        }

        let initialCheckpoint = try await store.configurationGenerationCheckpoint()
        let noAccount = ConfigurationGenerationOwnerState(
            scope: try Scope(installationID: fixture.installationID), generations: ContextGenerations(), ownerRevision: 0
        )
        let unboundAccountGeneration = ConfigurationGenerationOwnerState(
            scope: scopeA, generations: ContextGenerations(), ownerRevision: 1
        )
        let missingAccountGeneration = intent(noAccount, unboundAccountGeneration, initialCheckpoint, attempt: 80)
        try await expectFailure(.invalidInput) {
            try await store.beginConfigurationGenerationTransition(
                missingAccountGeneration, registrationToken: UUID(), deadline: fixture.generationDeadline
            )
        }
        let afterInvalidScope = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(afterInvalidScope.state, initialCheckpoint.state)
        XCTAssertEqual(afterInvalidScope.storeRevision, initialCheckpoint.storeRevision)

        let first = intent(a7, a8, initialCheckpoint, attempt: 81)
        let authority = try SyntheticGenerationAuthority.unstarted(first)
        let token = try await store.registerConfigurationGenerationAuthority(authority)
        try await commitGenerationTransition(fixture: fixture, store: store, intent: first, authority: authority, token: token)

        let switchToB = intent(a8, b1, try await store.configurationGenerationCheckpoint(), attempt: 82)
        try await commitGenerationTransition(fixture: fixture, store: store, intent: switchToB, authority: authority, token: token)

        let returnToA8 = intent(b1, a8Return, try await store.configurationGenerationCheckpoint(), attempt: 83)
        try await commitGenerationTransition(fixture: fixture, store: store, intent: returnToA8, authority: authority, token: token)

        let afterSameGeneration = try await store.configurationGenerationCheckpoint()
        let advanceA = intent(a8Return, a9, afterSameGeneration, attempt: 84)
        try await commitGenerationTransition(fixture: fixture, store: store, intent: advanceA, authority: authority, token: token)

        let persistedA = try await store.read(
            owner: .accounts, key: .account(accountA), scope: scopeA, generations: a9.generations
        )
        guard case .account(let persistedAccount)? = persistedA else {
            return XCTFail("The higher committed account generation must remain readable from its exact scope.")
        }
        XCTAssertEqual(persistedAccount.reference.generation, a9.generations.account)
        XCTAssertEqual(persistedAccount.reference.revision.rawValue, a9.ownerRevision)

        let afterHigherGeneration = try await store.configurationGenerationCheckpoint()
        let independent = intent(a9, c1, afterHigherGeneration, attempt: 85)
        try await commitGenerationTransition(fixture: fixture, store: store, intent: independent, authority: authority, token: token)
        let checkpoint = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(checkpoint.committedReceipts.first?.intent.proposed, c1)

        let staleA = ConfigurationGenerationOwnerState(
            scope: scopeA, generations: ContextGenerations(account: AccountGeneration(rawValue: 7)), ownerRevision: 13
        )
        let regressA = intent(c1, staleA, checkpoint, attempt: 86)
        await authority.set(try fixture.unstarted(regressA))
        try await expectFailure(.staleGeneration) {
            try await store.beginConfigurationGenerationTransition(
                regressA, registrationToken: token, deadline: fixture.generationDeadline
            )
        }
        let afterRejectedA = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(afterRejectedA.state, checkpoint.state)
        XCTAssertEqual(afterRejectedA.storeRevision, checkpoint.storeRevision)
        XCTAssertNil(afterRejectedA.state.pending)
        try await store.close()
    }

    func testHigherAccountGenerationIsAcceptedWhenReturningDirectlyFromAnotherAccount() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        _ = try await repository.snapshot(fixture.settingScope)

        let accountA = AccountID(rawValue: fixture.id(57))
        let accountB = AccountID(rawValue: fixture.id(58))
        let scopeA = try Scope(installationID: fixture.installationID, accountID: accountA)
        let scopeB = try Scope(installationID: fixture.installationID, accountID: accountB)
        let a7 = ConfigurationGenerationOwnerState(
            scope: scopeA, generations: ContextGenerations(account: AccountGeneration(rawValue: 7)), ownerRevision: 7
        )
        let a8 = ConfigurationGenerationOwnerState(
            scope: scopeA, generations: ContextGenerations(account: AccountGeneration(rawValue: 8)), ownerRevision: 8
        )
        let b1 = ConfigurationGenerationOwnerState(
            scope: scopeB, generations: ContextGenerations(account: AccountGeneration(rawValue: 1)), ownerRevision: 9
        )
        let a9 = ConfigurationGenerationOwnerState(
            scope: scopeA, generations: ContextGenerations(account: AccountGeneration(rawValue: 9)), ownerRevision: 10
        )
        let registration = ConfigurationGenerationRegistration(
            owner: .accounts, authorityID: fixture.id(76), instanceID: fixture.id(78)
        )
        func intent(
            _ previous: ConfigurationGenerationOwnerState,
            _ proposed: ConfigurationGenerationOwnerState,
            _ checkpoint: ConfigurationGenerationCheckpoint,
            attempt: UInt8
        ) -> ConfigurationGenerationIntent {
            ConfigurationGenerationIntent(
                schemaID: fixture.schema.id.rawValue,
                writerVersion: fixture.schema.version,
                registration: registration,
                operation: OperationIdentity(
                    operationID: fixture.operationID,
                    attemptID: AttemptID(fixture.id(attempt))
                ),
                previous: previous,
                proposed: proposed,
                expectedStoreRevision: checkpoint.storeRevision.value,
                expectedAdmissionRevision: checkpoint.state.admissionRevision
            )
        }

        let first = intent(a7, a8, try await store.configurationGenerationCheckpoint(), attempt: 90)
        let authority = try SyntheticGenerationAuthority.unstarted(first)
        let token = try await store.registerConfigurationGenerationAuthority(authority)
        try await commitGenerationTransition(fixture: fixture, store: store, intent: first, authority: authority, token: token)

        let switchToB = intent(a8, b1, try await store.configurationGenerationCheckpoint(), attempt: 91)
        try await commitGenerationTransition(fixture: fixture, store: store, intent: switchToB, authority: authority, token: token)

        let returnToA9 = intent(b1, a9, try await store.configurationGenerationCheckpoint(), attempt: 92)
        try await commitGenerationTransition(fixture: fixture, store: store, intent: returnToA9, authority: authority, token: token)

        let persistedA = try await store.read(
            owner: .accounts, key: .account(accountA), scope: scopeA, generations: a9.generations
        )
        guard case .account(let persistedAccount)? = persistedA else {
            return XCTFail("A higher generation must be readable after direct account reentry.")
        }
        XCTAssertEqual(persistedAccount.reference.generation, a9.generations.account)
        XCTAssertEqual(persistedAccount.reference.revision.rawValue, a9.ownerRevision)
        try await store.close()
    }

    func testUncommittedAccountGenerationDoesNotAdvanceDurableLineage() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        _ = try await repository.snapshot(fixture.settingScope)

        let account = AccountID(rawValue: fixture.id(54))
        let scope = try Scope(installationID: fixture.installationID, accountID: account)
        let a7 = ConfigurationGenerationOwnerState(
            scope: scope, generations: ContextGenerations(account: AccountGeneration(rawValue: 7)), ownerRevision: 7
        )
        let a8 = ConfigurationGenerationOwnerState(
            scope: scope, generations: ContextGenerations(account: AccountGeneration(rawValue: 8)), ownerRevision: 8
        )
        let a10 = ConfigurationGenerationOwnerState(
            scope: scope, generations: ContextGenerations(account: AccountGeneration(rawValue: 10)), ownerRevision: 9
        )
        let a9 = ConfigurationGenerationOwnerState(
            scope: scope, generations: ContextGenerations(account: AccountGeneration(rawValue: 9)), ownerRevision: 9
        )
        let registration = ConfigurationGenerationRegistration(
            owner: .accounts, authorityID: fixture.id(72), instanceID: fixture.id(74)
        )
        func intent(
            _ previous: ConfigurationGenerationOwnerState,
            _ proposed: ConfigurationGenerationOwnerState,
            _ checkpoint: ConfigurationGenerationCheckpoint,
            attempt: UInt8
        ) -> ConfigurationGenerationIntent {
            ConfigurationGenerationIntent(
                schemaID: fixture.schema.id.rawValue,
                writerVersion: fixture.schema.version,
                registration: registration,
                operation: OperationIdentity(
                    operationID: fixture.operationID,
                    attemptID: AttemptID(fixture.id(attempt))
                ),
                previous: previous,
                proposed: proposed,
                expectedStoreRevision: checkpoint.storeRevision.value,
                expectedAdmissionRevision: checkpoint.state.admissionRevision
            )
        }

        let first = intent(a7, a8, try await store.configurationGenerationCheckpoint(), attempt: 87)
        let authority = try SyntheticGenerationAuthority.unstarted(first)
        let token = try await store.registerConfigurationGenerationAuthority(authority)
        try await commitGenerationTransition(fixture: fixture, store: store, intent: first, authority: authority, token: token)

        let beforeUnstarted = try await store.configurationGenerationCheckpoint()
        let unstarted = intent(a8, a10, beforeUnstarted, attempt: 88)
        await authority.set(try fixture.unstarted(unstarted))
        _ = try await store.beginConfigurationGenerationTransition(
            unstarted, registrationToken: token, deadline: fixture.generationDeadline
        )
        let unstartedReceipt = try await store.reconcileConfigurationGenerationTransition(unstarted, registrationToken: token)
        XCTAssertNil(unstartedReceipt.ownerCommit)
        let afterUnstarted = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(afterUnstarted.committedReceipts.first?.intent.proposed, a8)

        let legitimate = intent(a8, a9, afterUnstarted, attempt: 89)
        await authority.set(try fixture.unstarted(legitimate))
        _ = try await store.beginConfigurationGenerationTransition(
            legitimate, registrationToken: token, deadline: fixture.generationDeadline
        )
        let legitimateReceipt = try await store.reconcileConfigurationGenerationTransition(legitimate, registrationToken: token)
        XCTAssertNil(legitimateReceipt.ownerCommit)
        let finalCheckpoint = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(finalCheckpoint.committedReceipts.first?.intent.proposed, a8)
        try await store.close()
    }

    func testTransitionBeginningAfterConfigurationPreflightIsRejectedInsideSave() async throws {
        let fixture = try ConfigurationRepositoryFixture(version: PrivateStore.providerResetWriterSchemaVersion)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let original = try await repository.snapshot(fixture.settingScope)
        let firstCheckpoint = try await store.configurationGenerationCheckpoint()
        let firstIntent = try fixture.generationIntent(at: firstCheckpoint)
        let accounts = try SyntheticGenerationAuthority.unstarted(firstIntent)
        let firstToken = try await store.registerConfigurationGenerationAuthority(accounts)
        let firstPreparation = try await store.beginConfigurationGenerationTransition(
            firstIntent, registrationToken: firstToken, deadline: fixture.generationDeadline
        )
        let firstDispatch = try await store.dispatchConfigurationGenerationTransition(firstPreparation)
        let batch = try fixture.generationBatch(for: firstIntent)
        let ownerRevision = try await store.revision(for: batch.scope, generations: batch.generations)
        _ = try await store.commitConfigurationGenerationOwner(batch, expectedRevision: ownerRevision, dispatch: firstDispatch)
        let pending = try await store.configurationGenerationCheckpoint()
        let witness = try XCTUnwrap(pending.state.pending?.ownerCommit)
        await accounts.set(try fixture.committed(firstIntent, witness: witness))
        _ = try await store.reconcileConfigurationGenerationTransition(firstIntent, registrationToken: firstToken)

        let plan = try await repository.preview(fixture.draft(base: original, value: "blocked-at-save"), expectedRevision: 0)
        let afterFirst = try await store.configurationGenerationCheckpoint()
        let nextIntent = try fixture.generationIntent(at: afterFirst, owner: .devices, attempt: 68)
        let devices = try SyntheticGenerationAuthority.unstarted(nextIntent)
        let deviceToken = try await store.registerConfigurationGenerationAuthority(devices)

        let gate = ConfigurationCommitGate()
        await accounts.pauseNextRead(at: gate)
        let writer = Task { try await repository.commit(plan) }
        await gate.waitUntilParked()
        _ = try await store.beginConfigurationGenerationTransition(
            nextIntent, registrationToken: deviceToken, deadline: fixture.generationDeadline
        )
        await gate.release()
        try await expectFailure(.staleGeneration) { try await writer.value }
        let snapshot = try await repository.snapshot(fixture.settingScope)
        XCTAssertEqual(snapshot, original)
        let finalState = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(finalState.state.pending?.intent, nextIntent)
        try await store.close()
    }

    func testTransitionFailureAndCancellationKeepTheCorrectDurableBoundary() async throws {
        let fixture = try ConfigurationRepositoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let initial = try await repository.snapshot(fixture.settingScope)
        let plan = try await repository.preview(fixture.draft(base: initial, value: "last-good"), expectedRevision: 0)
        let checkpoint = try await store.configurationGenerationCheckpoint()
        let intent = try fixture.generationIntent(at: checkpoint)
        let beginGate = ConfigurationCommitGate()
        let authority = try SyntheticGenerationAuthority.unstarted(intent, gate: beginGate)
        let token = try await store.registerConfigurationGenerationAuthority(authority)
        let cancelled = Task {
            try await store.beginConfigurationGenerationTransition(intent, registrationToken: token, deadline: fixture.generationDeadline)
        }
        await beginGate.waitUntilParked()
        cancelled.cancel()
        await beginGate.release()
        try await expectFailure(.cancelled) { try await cancelled.value }

        try await expectFailure(.deadlineExceeded) {
            try await store.beginConfigurationGenerationTransition(
                intent, registrationToken: token, deadline: MonotonicDeadline(instant: fixture.clock.now())
            )
        }
        await store.armFaultForTesting(.saveFailedBeforeCommit)
        try await expectFailure(.persistenceFailure) {
            try await store.beginConfigurationGenerationTransition(intent, registrationToken: token, deadline: fixture.generationDeadline)
        }
        let afterFailure = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(afterFailure.state, checkpoint.state)
        XCTAssertEqual(afterFailure.storeRevision, checkpoint.storeRevision)

        await store.armFaultForTesting(.unknownAfterSave)
        try await expectFailure(.unknownOutcome) {
            try await store.beginConfigurationGenerationTransition(intent, registrationToken: token, deadline: fixture.generationDeadline)
        }
        let closed = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(closed.state.pending?.intent, intent)
        try await expectFailure(.unavailable) { try await repository.commit(plan) }
        _ = try await store.reconcileConfigurationGenerationTransition(intent, registrationToken: token)

        let ready = try await store.configurationGenerationCheckpoint()
        let next = try fixture.generationIntent(at: ready, attempt: 52)
        await authority.set(try fixture.unstarted(next))
        let pending = try await store.beginConfigurationGenerationTransition(
            next, registrationToken: token, deadline: fixture.generationDeadline
        )
        let processGate = PrivateStoreProcessGate.shared
        await processGate.acquire()
        let dispatch = Task { try await store.dispatchConfigurationGenerationTransition(pending) }
        await processGate.waitForQueuedEntryForTesting()
        dispatch.cancel()
        await processGate.release()
        try await expectFailure(.cancelled) { try await dispatch.value }
        let beforeDispatch = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(beforeDispatch.state.pending?.phase, .pending)
        let liveDispatch = try await store.dispatchConfigurationGenerationTransition(pending)
        let cancelledRead = ConfigurationCommitGate()
        await authority.pauseNextRead(at: cancelledRead)
        let completion = Task {
            try await store.reconcileConfigurationGenerationTransition(next, registrationToken: token)
        }
        await cancelledRead.waitUntilParked()
        completion.cancel()
        await cancelledRead.release()
        try await expectFailure(.cancelled) { try await completion.value }
        let afterDispatch = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(afterDispatch.state.pending?.phase, .dispatched)
        try await expectFailure(.unavailable) { try await repository.commit(plan) }

        fixture.clock.set(uptimeNanoseconds: fixture.generationDeadline.instant.uptimeNanoseconds)
        let ownerBatch = try fixture.generationBatch(for: next)
        let ownerRevision = try await store.revision(for: ownerBatch.scope, generations: ownerBatch.generations)
        try await expectFailure(.deadlineExceeded) {
            try await store.commitConfigurationGenerationOwner(ownerBatch, expectedRevision: ownerRevision, dispatch: liveDispatch)
        }
        try await expectFailure(.staleGeneration) {
            try await store.reconcileConfigurationGenerationTransition(next, registrationToken: token)
        }
        let expired = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(expired.state, afterDispatch.state)
        XCTAssertEqual(expired.storeRevision, afterDispatch.storeRevision)
        try await store.close()
    }

    func testAdmittedDeviceBatchCannotBeReplacedOrReusedAcrossAnUnresolvedAttempt() async throws {
        let fixture = try ConfigurationRepositoryFixture(version: PrivateStore.providerResetWriterSchemaVersion)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else { return XCTFail("Current writer is unavailable.") }
        let checkpoint = try await store.configurationGenerationCheckpoint()
        let intent = try fixture.generationIntent(at: checkpoint, owner: .devices)
        let authority = try SyntheticGenerationAuthority.unstarted(intent)
        let token = try await store.registerConfigurationGenerationAuthority(authority)
        let batch = try fixture.generationBatch(for: intent)
        let base = try await store.revision(for: batch.scope, generations: batch.generations)
        try await expectFailure(.userRejected) { try await store.commit(batch, expectedRevision: base) }
        let prepared = try await store.beginConfigurationGenerationTransition(
            intent, registrationToken: token, deadline: fixture.generationDeadline
        )
        let dispatch = try await store.dispatchConfigurationGenerationTransition(prepared)
        let other = try fixture.generationBatch(for: fixture.generationIntent(at: checkpoint, owner: .devices, attempt: 63))
        try await expectFailure(.userRejected) {
            try await store.commitConfigurationGenerationOwner(other, expectedRevision: base, dispatch: dispatch)
        }
        let receipt = try await store.commitConfigurationGenerationOwner(batch, expectedRevision: base, dispatch: dispatch)
        XCTAssertEqual(receipt.certainty, .confirmed)
        let saved = try await store.configurationGenerationCheckpoint()
        let replay = try await store.commitConfigurationGenerationOwner(batch, expectedRevision: base, dispatch: dispatch)
        XCTAssertEqual(replay, receipt)
        let replayed = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(replayed.storeRevision, saved.storeRevision)

        let nextRevision = try XCTUnwrap(receipt.resultingRevision)
        let changedBatch = try fixture.generationBatch(for: intent, batchID: fixture.id(64))
        try await expectFailure(.staleGeneration) {
            try await store.commitConfigurationGenerationOwner(changedBatch, expectedRevision: nextRevision, dispatch: dispatch)
        }
        let witness = try XCTUnwrap(saved.state.pending?.ownerCommit)
        let replacement = SyntheticGenerationAuthority(
            registration: fixture.replacement(for: intent, instance: 65),
            evidence: try fixture.committed(intent, witness: witness)
        )
        let newToken = try await store.registerConfigurationGenerationAuthority(replacement)
        try await expectFailure(.unavailable) {
            try await store.commitConfigurationGenerationOwner(batch, expectedRevision: base, dispatch: dispatch)
        }
        let resolved = try await store.reconcileConfigurationGenerationTransition(intent, registrationToken: newToken)
        XCTAssertEqual(resolved.ownerCommit, witness)
        try await store.close()
    }

    func testMissingCorruptAndUnsupportedControlRecordsDoNotOpenOrRewriteLastGood() async throws {
        for mutation in GenerationControlCorruption.allCases {
            let fixture = try ConfigurationRepositoryFixture()
            defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
            let store = fixture.makeStore()
            let repository = try fixture.makeRepository(store: store)
            let base = try await repository.snapshot(fixture.settingScope)
            let plan = try await repository.preview(fixture.draft(base: base, value: "last-good"), expectedRevision: 0)
            _ = try await repository.commit(plan)
            let checkpoint = try await store.configurationGenerationCheckpoint()
            let intent = try fixture.generationIntent(at: checkpoint)
            let owner = try SyntheticGenerationAuthority.unstarted(intent)
            let token = try await store.registerConfigurationGenerationAuthority(owner)
            _ = try await store.beginConfigurationGenerationTransition(intent, registrationToken: token, deadline: fixture.generationDeadline)
            try await store.close()

            let expected = try mutation.alterFixture(fixture)
            let reopened = fixture.makeStore()
            guard case .corrupt(let failure) = try await reopened.open(fixture.schema) else {
                return XCTFail("A missing or unsupported control row must fail closed.")
            }
            XCTAssertEqual(failure.code, .integrityFailure)
            try await reopened.close()
            XCTAssertEqual(try mutation.fixtureConfiguration(fixture), expected)
        }
    }

    private func commitGenerationTransition(
        fixture: ConfigurationRepositoryFixture,
        store: PrivateStore,
        intent: ConfigurationGenerationIntent,
        authority: SyntheticGenerationAuthority,
        token: UUID
    ) async throws {
        await authority.set(try fixture.unstarted(intent))
        let preparation = try await store.beginConfigurationGenerationTransition(
            intent, registrationToken: token, deadline: fixture.generationDeadline
        )
        let dispatch = try await store.dispatchConfigurationGenerationTransition(preparation)
        let batch = try fixture.generationBatch(for: intent)
        let expectedRevision = try await store.revision(for: batch.scope, generations: batch.generations)
        let receipt = try await store.commitConfigurationGenerationOwner(
            batch, expectedRevision: expectedRevision, dispatch: dispatch
        )
        XCTAssertEqual(receipt.certainty, .confirmed)
        let pending = try await store.configurationGenerationCheckpoint()
        let witness = try XCTUnwrap(pending.state.pending?.ownerCommit)
        await authority.set(try fixture.committed(intent, witness: witness))
        let reconciled = try await store.reconcileConfigurationGenerationTransition(intent, registrationToken: token)
        XCTAssertEqual(reconciled.intent, intent)
        XCTAssertEqual(reconciled.ownerCommit, witness)
    }

    private func expectFailure<T>(
        _ code: FailureCode, file: StaticString = #filePath, line: UInt = #line, _ work: () async throws -> T
    ) async throws {
        do {
            _ = try await work()
            XCTFail("Expected a typed failure.", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
        }
    }

    private func makeInventoryRepository(
        fixture: ConfigurationRepositoryFixture,
        scopes: [SettingScope],
        rootURL: URL? = nil
    ) throws -> (PrivateStore, ConfigurationRepository, ImportArtifactReader, ImportRetentionAuthority) {
        let store = fixture.makeStore(rootURL: rootURL)
        let artifact = try fixture.configurationArtifact()
        let fence = ConfigurationGenerationFenceCoordinator(
            initial: Dictionary(uniqueKeysWithValues: scopes.map { ($0.identity, fixture.generations) }),
            clock: fixture.clock
        )
        let reader = ImportArtifactReader(
            artifact: artifact,
            settingID: fixture.settingID,
            clock: fixture.clock,
            store: store,
            schema: fixture.schema
        )
        let authority = ImportRetentionAuthority(clock: fixture.clock)
        let repository = ConfigurationRepository(
            store: store,
            schema: fixture.schema,
            settingSchema: fixture.settingSchema,
            currentGenerations: { scope in try await fence.currentGenerations(for: scope.identity) },
            clock: fixture.clock,
            generationFence: fence,
            artifactReader: reader,
            retentionAuthority: authority
        )
        return (store, repository, reader, authority)
    }

    private func seedRetainedReferences(
        count: Int,
        artifact: ArtifactRef,
        scope: SettingScope,
        repository: ConfigurationRepository
    ) async throws -> [UUID] {
        var ids: [UUID] = []
        for _ in 0..<count {
            let plan = try await repository.importCandidate(artifact, scope: scope)
            _ = try await repository.commit(plan)
            ids.append(plan.id)
        }
        return ids
    }
}

private struct InterleavingConfigurationFence: ConfigurationGenerationFence {
    let base: ConfigurationGenerationFenceCoordinator
    let beforeAdmission: @Sendable () async throws -> Void

    func currentGenerations(for scope: Scope) async throws -> ContextGenerations {
        try await base.currentGenerations(for: scope)
    }

    func withExclusiveMutation(
        scope: Scope, expected: ContextGenerations, operation: OperationIdentity, deadline: MonotonicDeadline,
        body: @escaping @Sendable () async throws -> CommitReceipt
    ) async throws -> CommitReceipt {
        try await beforeAdmission()
        return try await base.withExclusiveMutation(scope: scope, expected: expected, operation: operation, deadline: deadline, body: body)
    }
}

private actor ConfigurationCommitGate {
    private var parkedContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var isParked = false

    func waitUntilReleased() async {
        await withCheckedContinuation { continuation in
            isParked = true
            parkedContinuation?.resume()
            parkedContinuation = nil
            releaseContinuation = continuation
        }
    }

    func waitUntilParked() async {
        guard !isParked else { return }
        await withCheckedContinuation { continuation in
            parkedContinuation = continuation
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor ConfigurationSnapshotCapture {
    private var snapshots: [ConfigSnapshot] = []

    func append(_ snapshot: ConfigSnapshot) { snapshots.append(snapshot) }
    func snapshot(at index: Int) -> ConfigSnapshot? {
        snapshots.indices.contains(index) ? snapshots[index] : nil
    }
}

private struct ConfigurationRepositoryFixture: Sendable {
    let rootURL: URL
    let installationID: InstallationID
    let settingScope: SettingScope
    let accountScope: SettingScope
    let generations = ContextGenerations()
    let schema: StoreSchema
    let settingSchema: SettingSchema
    let settingID: SettingID
    let operationID: OperationID
    let clock = ConfigurationRepositoryTestClock()

    init(version: UInt32 = PrivateStore.configurationWriterSchemaVersion) throws {
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTCFG0003-\(UUID().uuidString)", isDirectory: true)
        installationID = InstallationID(rawValue: UUID())
        settingScope = try SettingScope(installationID: installationID)
        accountScope = try SettingScope(
            installationID: installationID,
            accountID: AccountID(Self.id(2))
        )
        schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()), version: version, minimumReadableVersion: 1)
        settingID = try SettingID("SET-001")
        operationID = OperationID(rawValue: Self.id(1))
        let definition = try SettingDefinition(
            id: settingID,
            valueKind: .string,
            defaultValue: .value(try SettingValue(string: "upstream")),
            businessOwner: .application,
            scopes: [.global, .account, .accountProvider],
            migration: .versionedRevalidation,
            effect: .none,
            transition: .none,
            requiresExplicitAuthorization: false
        )
        settingSchema = try SettingSchema(descriptors: [SettingDescriptor(definition: definition)])
    }

    func makeStore(rootURL: URL? = nil) -> PrivateStore {
        PrivateStore(
            rootURL: rootURL ?? self.rootURL,
            installationID: installationID,
            clock: clock,
            writerAuthorized: true
        )
    }

    func makeRepository(store: PrivateStore) throws -> ConfigurationRepository {
        ConfigurationRepository(
            store: store,
            schema: schema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(
                initial: [
                    settingScope.identity: generations,
                    accountScope.identity: generations
                ],
                clock: clock
            )
        )
    }

    func context(
        revision: UInt64,
        deadline: Date = Date(timeIntervalSinceNow: 60)
    ) throws -> FrozenContext {
        try FrozenContext(
            operationID: operationID,
            scope: settingScope.identity,
            configurationRevision: ConfigurationRevision(rawValue: revision),
            generations: generations,
            deadline: OperationDeadline(instant: deadline),
            interactionPolicy: .foreground
        )
    }

    func draft(
        base: ConfigSnapshot,
        value: String,
        scope: SettingScope? = nil,
        generations: ContextGenerations? = nil
    ) throws -> ConfigDraft {
        let targetScope = scope ?? settingScope
        let targetGenerations = generations ?? self.generations
        let identity = SettingIdentity(id: settingID, scope: targetScope)
        return try ConfigDraft(
            scope: targetScope,
            baseSnapshotID: base.id,
            context: try FrozenContext(
                operationID: operationID,
                scope: targetScope.identity,
                configurationRevision: base.revision,
                generations: targetGenerations,
                deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)),
                interactionPolicy: .foreground
            ),
            changes: [SettingChange.set(try SettingValue(string: value), for: identity)]
        )
    }

    func resetDraft(base: ConfigSnapshot) throws -> ConfigDraft {
        try ConfigDraft(
            scope: settingScope,
            baseSnapshotID: base.id,
            context: context(revision: base.revision.rawValue),
            changes: [SettingChange.reset(SettingIdentity(id: settingID, scope: settingScope))]
        )
    }

    func id(_ value: UInt8) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[15] = value
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    func configurationArtifact() throws -> ArtifactRef {
        let digest = try SHA256Digest(bytes: Data(repeating: 0x2A, count: 32))
        return try ArtifactRef(
            id: ArtifactID(
                digest: ArtifactContentDigest(digest: digest),
                kind: ArtifactKindID(rawValue: "cfg")
            ),
            byteCount: 32,
            storageReferenceID: id(90)
        )
    }

    static func id(_ value: UInt8) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[15] = value
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

private enum ConfigurationSnapshotStreamOutcome: Sendable {
    case snapshot(ConfigSnapshot)
    case failure(FailureCode?)
    case ended
}

private actor PostCommitGenerationTransitionFence: ConfigurationGenerationFence {
    private var currentByScope: [Scope: ContextGenerations]
    private let afterMutationByScope: [Scope: ContextGenerations]
    private var committedScopes: Set<Scope> = []

    init(initial: [Scope: ContextGenerations], afterMutation: [Scope: ContextGenerations]) {
        currentByScope = initial
        afterMutationByScope = afterMutation
    }

    func currentGenerations(for scope: Scope) async throws -> ContextGenerations {
        guard let current = currentByScope[scope] else {
            throw NSError(domain: "BSTCFG0003Tests", code: 2)
        }
        return current
    }

    func authoritativeGenerations(for scope: Scope) throws -> ContextGenerations {
        guard !committedScopes.contains(scope), let current = currentByScope[scope] else {
            throw Failure(
                classification: FailureClassification(
                    domain: .cancellation,
                    code: .cancelled,
                    phase: .observing,
                    retry: .newAttempt,
                    effectCertainty: .cancelled,
                    recoveryAction: .startNewAttempt
                )
            )
        }
        return current
    }

    func withExclusiveMutation(
        scope: Scope,
        expected: ContextGenerations,
        operation: OperationIdentity,
        deadline: MonotonicDeadline,
        body: @escaping @Sendable () async throws -> CommitReceipt
    ) async throws -> CommitReceipt {
        guard currentByScope[scope] == expected else {
            throw NSError(domain: "BSTCFG0003Tests", code: 3)
        }
        let receipt = try await body()
        if let next = afterMutationByScope[scope] {
            currentByScope[scope] = next
        }
        committedScopes.insert(scope)
        return receipt
    }
}

private actor GenerationSequence {
    private var values: [ContextGenerations]

    init(values: [ContextGenerations]) {
        self.values = values
    }

    func next() -> ContextGenerations {
        if values.count > 1 {
            return values.removeFirst()
        }
        return values[0]
    }
}

private actor PostCommitGenerationFailureSequence {
    private let expected: ContextGenerations
    private var remainingSuccessfulReads: Int

    init(expected: ContextGenerations, successfulReads: Int) {
        self.expected = expected
        self.remainingSuccessfulReads = successfulReads
    }

    func next() throws -> ContextGenerations {
        guard remainingSuccessfulReads > 0 else {
            throw NSError(domain: "BSTCFG0003Tests", code: 1)
        }
        remainingSuccessfulReads -= 1
        return expected
    }
}

private final class ConfigurationRepositoryTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var uptime: UInt64 = 100

    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(uptimeNanoseconds: uptime) } }

    func set(uptimeNanoseconds: UInt64) { lock.withLock { uptime = uptimeNanoseconds } }
}

private actor ImportArtifactReader: ConfigurationArtifactReader {
    private let artifact: ArtifactRef
    private let settingID: SettingID
    private let clock: any MonotonicClock
    private let store: PrivateStore?
    private let schema: StoreSchema?
    private(set) var acquireCount: UInt64 = 0
    private var failNextReleaseFlag = false
    private var nextReleaseGate: ConfigurationCommitGate?
    private(set) var releaseCount = 0

    init(
        artifact: ArtifactRef,
        settingID: SettingID,
        clock: any MonotonicClock,
        store: PrivateStore? = nil,
        schema: StoreSchema? = nil
    ) {
        self.artifact = artifact
        self.settingID = settingID
        self.clock = clock
        self.store = store
        self.schema = schema
    }

    func acquire(_ request: ConfigurationArtifactReadRequest) async throws -> ConfigurationArtifactLease {
        XCTAssertEqual(request.artifact, artifact)
        acquireCount += 1
        let file = try ProtectedFileReference(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000042")!,
            rootID: UUID(uuidString: "00000000-0000-0000-0000-000000000043")!,
            owner: .artifacts,
            operation: request.operation,
            scope: request.scope.identity,
            generations: request.generations,
            digest: artifact.id.digest.digest,
            byteCount: artifact.byteCount,
            revision: 1
        )
        return try ConfigurationArtifactLease(
            id: Self.uuid(0x44 + acquireCount),
            artifact: artifact,
            protectedFile: file,
            operation: request.operation,
            scope: request.scope,
            generations: request.generations,
            artifactRevision: 1,
            holderRevision: 1,
            deadline: request.deadline,
            issuedAt: clock.now()
        )
    }

    func readCandidate(_ lease: ConfigurationArtifactLease) async throws -> ConfigurationCandidate {
        let revision: UInt64
        if let store, let schema,
           let current = try await store.readLatestConfiguration(
                scope: lease.scope,
                generations: lease.generations,
                schema: schema
           ) {
            revision = current.revision.rawValue
        } else {
            revision = 0
        }
        let baseID = ConfigSnapshotID(
            scope: lease.scope.identity,
            schemaVersion: 1,
            revision: ConfigurationRevision(rawValue: revision)
        )
        let context = try FrozenContext(
            operationID: lease.operation.operationID,
            scope: lease.scope.identity,
            configurationRevision: ConfigurationRevision(rawValue: revision),
            generations: lease.generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)),
            interactionPolicy: .foreground
        )
        return try ConfigurationCandidate(
            scope: lease.scope,
            baseSnapshotID: baseID,
            context: context,
            entries: [try SettingCandidateEntry(
                identifier: settingID.rawValue,
                value: SettingCandidateValue(settingValue: try SettingValue(string: "imported"))
            )]
        )
    }

    func release(_ lease: ConfigurationArtifactLease) async throws {
        releaseCount += 1
        if let gate = nextReleaseGate {
            nextReleaseGate = nil
            await gate.waitUntilReleased()
        }
        guard !failNextReleaseFlag else {
            failNextReleaseFlag = false
            throw NSError(domain: "BSTCFG0003Tests.Release", code: 1)
        }
    }

    func failNextRelease() {
        failNextReleaseFlag = true
    }

    func pauseNextRelease(at gate: ConfigurationCommitGate) {
        nextReleaseGate = gate
    }

    private static func uuid(_ ordinal: UInt64) -> UUID {
        let bytes = [UInt8](repeating: 0, count: 8)
            + (0..<8).reversed().map { UInt8(truncatingIfNeeded: ordinal >> ($0 * 8)) }
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

private actor ImportRetentionAuthority: ConfigurationRetentionAuthority {
    private let clock: any MonotonicClock
    private let onAuthorize: (@Sendable () async throws -> Void)?
    private var authorizationSequence: UInt8 = 0x45
    private(set) var authorizeCount = 0
    private(set) var abandonCount = 0

    init(clock: any MonotonicClock, onAuthorize: (@Sendable () async throws -> Void)? = nil) {
        self.clock = clock
        self.onAuthorize = onAuthorize
    }

    func authorize(_ request: ConfigurationRetentionRequest) async throws -> ConfigurationRetentionApproval {
        authorizeCount += 1
        try await onAuthorize?()
        let approvalID = Self.uuid(authorizationSequence)
        authorizationSequence &+= 1
        return try ConfigurationRetentionApproval(
            id: approvalID,
            request: request,
            authorityRegistrationID: UUID(uuidString: "00000000-0000-0000-0000-000000000046")!,
            authorityInstanceID: UUID(uuidString: "00000000-0000-0000-0000-000000000047")!,
            authorityRevision: 1,
            expiresAt: Date(timeIntervalSinceReferenceDate: 4_000_000_000)
        )
    }

    func abandon(_ approval: ConfigurationRetentionApproval) async throws {
        abandonCount += 1
    }

    private static func uuid(_ lastByte: UInt8) -> UUID {
        let bytes = [UInt8](repeating: 0, count: 15) + [lastByte]
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
/// Synthetic original-owner authority. The completed-path test supplies a witness read from
/// the real admitted Core Data transaction and independently checks its owner record.
private actor SyntheticGenerationAuthority: ConfigurationGenerationOwnerAuthority {
    nonisolated let registration: ConfigurationGenerationRegistration
    private var evidence: ConfigurationGenerationReadback
    private var nextReadGate: ConfigurationCommitGate?

    init(
        registration: ConfigurationGenerationRegistration, evidence: ConfigurationGenerationReadback,
        gate: ConfigurationCommitGate? = nil
    ) {
        self.registration = registration
        self.evidence = evidence
        nextReadGate = gate
    }

    static func unstarted(
        _ intent: ConfigurationGenerationIntent, gate: ConfigurationCommitGate? = nil
    ) throws -> SyntheticGenerationAuthority {
        let evidence = try ConfigurationGenerationReadback.notStarted(
            intentDigest: intent.digest(), state: intent.previous, observationDigest: String(repeating: "a", count: 64)
        )
        return SyntheticGenerationAuthority(registration: intent.registration, evidence: evidence, gate: gate)
    }

    func set(_ evidence: ConfigurationGenerationReadback) { self.evidence = evidence }

    func pauseNextRead(at gate: ConfigurationCommitGate) { nextReadGate = gate }

    func readback(of intent: ConfigurationGenerationIntent) async throws -> ConfigurationGenerationReadback {
        let observed = evidence
        if let gate = nextReadGate {
            nextReadGate = nil
            await gate.waitUntilReleased()
        }
        return observed
    }
}

private extension ConfigurationRepositoryFixture {
    var generationDeadline: MonotonicDeadline {
        MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 10_000))
    }

    var ownerDigest: String { String(repeating: "a", count: 64) }

    func generationIntent(
        at checkpoint: ConfigurationGenerationCheckpoint, owner: ConfigurationGenerationOwner = .accounts,
        registration: ConfigurationGenerationRegistration? = nil,
        previous: ConfigurationGenerationOwnerState? = nil, attempt: UInt8 = 40
    ) throws -> ConfigurationGenerationIntent {
        let existingScope = owner == .accounts ? accountScope.identity : try Scope(installationID: installationID, deviceID: DeviceID(id(68)))
        let oldGenerations = owner == .accounts
            ? ContextGenerations(account: AccountGeneration(rawValue: 1))
            : ContextGenerations(device: DeviceGeneration(rawValue: 1))
        let old = previous ?? ConfigurationGenerationOwnerState(scope: existingScope, generations: oldGenerations, ownerRevision: 0)
        let ownerRevision = old.ownerRevision + 1
        let nextGenerations = owner == .accounts
            ? ContextGenerations(account: AccountGeneration(rawValue: ownerRevision + 1))
            : ContextGenerations(device: DeviceGeneration(rawValue: ownerRevision + 1))
        return ConfigurationGenerationIntent(
            schemaID: schema.id.rawValue, writerVersion: schema.version,
            registration: registration ?? ConfigurationGenerationRegistration(
                owner: owner, authorityID: id(owner == .accounts ? 70 : 71), instanceID: id(72)
            ),
            operation: OperationIdentity(operationID: operationID, attemptID: AttemptID(id(attempt))),
            previous: old,
            proposed: ConfigurationGenerationOwnerState(scope: existingScope, generations: nextGenerations, ownerRevision: ownerRevision),
            expectedStoreRevision: checkpoint.storeRevision.value, expectedAdmissionRevision: checkpoint.state.admissionRevision
        )
    }

    func replacement(for intent: ConfigurationGenerationIntent, instance: UInt8) -> ConfigurationGenerationRegistration {
        ConfigurationGenerationRegistration(
            owner: intent.registration.owner, authorityID: intent.registration.authorityID, instanceID: id(instance)
        )
    }

    func unstarted(_ intent: ConfigurationGenerationIntent) throws -> ConfigurationGenerationReadback {
        try .notStarted(intentDigest: intent.digest(), state: intent.previous, observationDigest: ownerDigest)
    }

    func committed(
        _ intent: ConfigurationGenerationIntent,
        witness: ConfigurationGenerationCommitWitness,
        state: ConfigurationGenerationOwnerState? = nil
    ) throws -> ConfigurationGenerationReadback {
        try .committed(
            intentDigest: intent.digest(), state: state ?? intent.proposed, witness: witness, observationDigest: ownerDigest
        )
    }

    func generationBatch(
        for intent: ConfigurationGenerationIntent, batchID: UUID? = nil
    ) throws -> OwnerMutationBatch {
        let state = intent.proposed
        let owner: StoreOwner
        let record: OwnerStoreRecord
        switch intent.registration.owner {
        case .accounts:
            owner = .accounts
            let reference = AccountReference(
                accountID: try XCTUnwrap(state.scope.accountID), revision: AccountRecordRevision(rawValue: state.ownerRevision),
                generation: try XCTUnwrap(state.generations.account)
            )
            let identity = try AppleAccountIdentityClaim(
                realmID: AppleRealmID(rawValue: "synthetic-configuration-tests"),
                dsid: AppleDSID(rawValue: reference.accountID.rawValue.uuidString)
            )
            record = try .account(AccountRecord(
                reference: reference, installationID: installationID, emailLocator: AccountEmailLocator(rawValue: "cfg-fixture@example.invalid"),
                displayName: "Synthetic Account", verifiedIdentity: VerifiedAppleAccountIdentity(claim: identity),
                status: .verified, selectedMembership: nil, credentialReference: nil
            ))
        case .devices:
            owner = .devices
            let digest = try SHA256Digest(bytes: Data(repeating: 0x33, count: 32))
            let peer = try PairingPeerBinding(
                deviceID: XCTUnwrap(state.scope.deviceID), protocolKind: .remotePairing,
                liveIdentifier: DevicePeerIdentifier("cfg-fixture"), publicKeyFingerprint: PublicKeyFingerprint(digest: digest)
            )
            record = try .device(DeviceIdentitySnapshot(
                peer: peer, model: "Synthetic Device", productType: "iPhone99,1", operatingSystemBuild: "23A100",
                evidence: RedactedEvidence(level: .cryptographicallyVerified, expectedDigest: digest, actualDigest: digest)
            ))
        }
        return try .ownerChanges(OwnerMutationPlan(
            id: batchID ?? intent.operation.attemptID.rawValue, owner: owner, operation: intent.operation,
            scope: state.scope, generations: state.generations, deadline: generationDeadline, mutations: [.upsert(record)]
        ))
    }
}

private enum GenerationControlCorruption: CaseIterable, Sendable {
    case missing, wireVersion, malformedPayload

    func alterFixture(_ fixture: ConfigurationRepositoryFixture) throws -> Data {
        try withFixture(fixture) { context in
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            request.predicate = NSPredicate(format: "keyFingerprint == %@", ConfigurationGenerationAdmissionStorage.stateKey)
            let row = try XCTUnwrap(try context.fetch(request).first)
            let original = try XCTUnwrap(row.value(forKey: "payload") as? Data)
            switch self {
            case .missing: context.delete(row)
            case .wireVersion:
                var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: String])
                let originalBytes = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(envelope["bytes"])))
                var state = try XCTUnwrap(JSONSerialization.jsonObject(with: originalBytes) as? [String: Any])
                state["version"] = 2
                let bytes = try JSONSerialization.data(withJSONObject: state, options: [.sortedKeys, .withoutEscapingSlashes])
                envelope["bytes"] = bytes.base64EncodedString()
                envelope["digest"] = PrivatePersistenceKey.fingerprint(bytes)
                row.setValue(try PrivatePersistenceKey.encode(envelope), forKey: "payload")
            case .malformedPayload:
                row.setValue(Data([0, 1, 2]), forKey: "payload")
            }
            try context.save()
            return try readConfiguration(context)
        }
    }

    func fixtureConfiguration(_ fixture: ConfigurationRepositoryFixture) throws -> Data {
        try withFixture(fixture) { context in try readConfiguration(context) }
    }

    private func readConfiguration(_ context: NSManagedObjectContext) throws -> Data {
        let config = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        config.predicate = NSPredicate(format: "ownerCode == 1 AND recordTypeCode == 1")
        let rows = try context.fetch(config)
        XCTAssertEqual(rows.count, 1)
        return try XCTUnwrap(rows.first?.value(forKey: "payload") as? Data)
    }

    private func withFixture(
        _ fixture: ConfigurationRepositoryFixture, _ work: @Sendable (NSManagedObjectContext) throws -> Data
    ) throws -> Data {
        let model = PrivateStore.makeModel()
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType, configurationName: nil,
            at: fixture.rootURL.appendingPathComponent(StoreMigrator.storeFileName)
        )
        defer { try? coordinator.remove(store) }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        return try context.performAndWait { try work(context) }
    }
}

