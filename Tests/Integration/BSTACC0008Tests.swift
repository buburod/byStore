import ByStoreDomain
@testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTACC0008Tests: XCTestCase {
    func testArchivedSwitchBackProbeAdmitsNewSessionAndRejectsObsoleteLease() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let a = try f.candidate(account: 1, revision: 1, generation: 1, session: 1, attempt: 1)
        let b = try f.candidate(account: 2, revision: 1, generation: 1, session: 1, attempt: 2)
        let aReplacement = try f.candidate(account: 1, revision: 2, generation: 2, session: 2, attempt: 3)
        _ = try await f.activate(a, selection: 1)
        let obsolete = try await f.owner.lease(a.scope, purpose: .signingIdentity)
        let second = try await f.select(b, source: a, selection: 1, destination: .new(b.scope.accountID))
        XCTAssertNotNil(second.ownerCommit)
        await expect(.unavailable) { try await f.owner.lease(a.scope, purpose: .signingIdentity) }

        let originalB = try await f.owner.lease(b.scope, purpose: .signingIdentity)
        let switched = try await f.select(aReplacement, source: b, selection: 2, destination: .existing(a.account.reference))
        XCTAssertNotNil(switched.ownerCommit)
        XCTAssertEqual(switched.intent.accountSelection?.subject?.generations, a.scope.generations)
        XCTAssertEqual(switched.intent.accountSelection?.source?.generations, b.scope.generations)

        let current = try await f.owner.lease(aReplacement.scope, purpose: .signingIdentity)
        XCTAssertNotEqual(current.reference, obsolete.reference)
        let session = try await f.owner.restore(obsolete.reference, scope: a.scope)
        XCTAssertEqual(session, .invalidated(obsolete.reference))
        await expect(.staleGeneration) { try await f.owner.withCurrentSigningAuthority(originalB) { true } }
        let replay = try await f.owner.reconcile(second.intent.operation)
        XCTAssertEqual(replay, second)
        let currentSelection = try await f.selection()
        XCTAssertEqual(currentSelection, switched)
        try await f.store.close()
    }

    func testIndependentAtoBtoCtoAWithFreeTeamAndFrozenJobs() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let a = try f.candidate(account: 1, revision: 1, generation: 5, session: 4, team: 3, attempt: 1)
        let b = try f.candidate(account: 2, revision: 1, generation: 90, session: 91, team: 92, attempt: 2)
        let c = try f.candidate(account: 3, revision: 1, generation: 2, session: 1, team: 1, attempt: 3)
        let back = try f.candidate(account: 1, revision: 2, generation: 6, session: 5, team: 4, attempt: 4)
        let frozen = try FrozenContext(operationID: a.plan.operation.operationID, scope: a.scope.scope,
            configurationRevision: ConfigurationRevision(rawValue: 11), generations: a.scope.generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 1_900_000_000)),
            interactionPolicy: .foreground)
        _ = try await f.activate(a, selection: 1)
        _ = try await f.select(b, source: a, selection: 1, destination: .new(b.scope.accountID))
        _ = try await f.select(c, source: b, selection: 2, destination: .new(c.scope.accountID))
        let request = try f.request(from: c, to: .existing(a.account.reference), selection: 3, candidate: back,
                                    policy: .requireExplicitReplan)
        let drain = RecordingAccountDrain(frozen: frozen)
        let workflow = AccountSwitching(select: { incoming, jobs in
            _ = try await f.perform(back, request: incoming, jobs: jobs)
        }, jobs: drain, clock: f.storage.clock)
        try await workflow.switchAccount(request)

        let lease = try await f.owner.lease(back.scope, purpose: .portalRead)
        XCTAssertEqual(lease.scope, back.scope)
        XCTAssertEqual(back.membership?.program, .free)
        let recorded = await drain.observations()
        XCTAssertEqual(recorded.requests, [request])
        XCTAssertEqual(recorded.frozen, frozen)
        let membership = try XCTUnwrap(back.membership)
        let persisted = try await f.store.read(owner: .accounts, key: .teamMembership(membership.reference.membershipID),
                                                scope: back.scope.scope, generations: back.scope.generations)
        XCTAssertEqual(persisted, .teamMembership(membership))
        let untouchedB = try await f.owner.account(b.account.reference, scope: b.scope)
        XCTAssertEqual(untouchedB, b.account)
        try await f.store.close()
    }

    func testStaleSourceDestinationAndSelectionRevisionsFailBeforeAuthentication() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let (a, b) = try await f.seedTwo()
        let next = try f.candidate(account: 1, revision: 2, generation: 2, session: 2, attempt: 3)
        let staleA = AccountReference(accountID: a.scope.accountID, revision: AccountRecordRevision(rawValue: 9),
                                     generation: a.account.reference.generation)
        let staleB = AccountReference(accountID: b.scope.accountID, revision: AccountRecordRevision(rawValue: 9),
                                     generation: b.account.reference.generation)
        let initialSelection = try await f.selection()
        for request in [
            try f.request(from: b, to: .existing(a.account.reference), selection: 1, candidate: next),
            try f.request(from: b, to: .existing(staleA), selection: 2, candidate: next),
            try AccountSwitchRequest(operation: next.plan.operation, source: staleB, sourceScope: b.scope,
              destination: .existing(a.account.reference), selectionRevision: 2, policy: .waitForSafeBoundary,
              deadline: next.plan.deadline)
        ] {
            await expect(.staleGeneration) {
                try await f.perform(next, request: request, authenticate: { _ in
                    XCTFail("Stale selection crossed the authentication boundary")
                    return next.proof(request)
                })
            }
        }
        let after = try await f.selection()
        XCTAssertEqual(after, initialSelection)
        try await f.store.close()
    }

    func testWrongIdentityAndRejectedAuthenticationKeepPreviousAuthority() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let (a, b) = try await f.seedTwo()
        let next = try f.candidate(account: 1, revision: 2, generation: 2, session: 2, attempt: 3)
        let request = try f.request(from: b, to: .existing(a.account.reference), selection: 2, candidate: next)
        await expect(.userRejected) {
            try await f.perform(next, request: request, authenticate: { _ in
                throw AccountRepositoryFailure.make(.userRejected, operation: request.operation)
            })
        }
        await expect(.staleGeneration) {
            try await f.perform(next, request: request, authenticate: { _ in
                AccountSwitchVerification(request: request, scope: next.scope, session: b.session, selectedMembership: nil)
            })
        }
        let mismatched = try f.candidate(account: 1, revision: 2, generation: 2, session: 2, attempt: 4,
                                         identity: f.identity(2))
        await expect(.conflictingIdentity) {
            try await f.select(mismatched, source: b, selection: 2, destination: .existing(a.account.reference))
        }
        let oldLease = try await f.owner.lease(b.scope, purpose: .portalRead)
        XCTAssertEqual(oldLease.reference, b.session.reference)
        let pending = try await f.store.configurationGenerationCheckpoint().state.pending
        XCTAssertNil(pending)
        try await f.store.close()
    }

    func testSelectedAccountCannotBeRebasedOnItsOwnObsoleteSessionOrTeamGeneration() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let a = try f.candidate(account: 1, revision: 1, generation: 4, session: 5, team: 3, attempt: 1)
        let b = try f.candidate(account: 2, revision: 1, generation: 1, session: 1, attempt: 2)
        _ = try await f.activate(a, selection: 1)
        _ = try await f.select(b, source: a, selection: 1, destination: .new(b.scope.accountID))
        for (generation, session, team, attempt) in [(4, 6, 4, 3), (5, 5, 4, 4), (5, 6, 3, 5)] {
            let stale = try f.candidate(account: 1, revision: 2, generation: UInt64(generation), session: UInt64(session),
                                        team: UInt64(team), attempt: UInt8(attempt))
            await expect(.staleGeneration) {
                try await f.select(stale, source: b, selection: 2, destination: .existing(a.account.reference))
            }
        }
        let selection = try await f.selection()
        XCTAssertEqual(selection.intent.proposed.scope, b.scope.scope)
        try await f.store.close()
    }

    func testCrossAccountSelectionWithoutScopedDrainCannotPublish() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let a = try f.candidate(account: 1, revision: 1, generation: 1, session: 1, attempt: 1)
        let b = try f.candidate(account: 2, revision: 1, generation: 1, session: 1, attempt: 2)
        _ = try await f.activate(a, selection: 1)
        await expect(.staleGeneration) { try await f.activate(b, selection: 2) }
        let oldLease = try await f.owner.lease(a.scope, purpose: .portalRead)
        XCTAssertEqual(oldLease.reference, a.session.reference)
        try await f.store.close()
    }

    func testConcurrentSwitchesAndInvalidationRejectSuspendedReplacements() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let (a, b) = try await f.seedTwo()
        let back = try f.candidate(account: 1, revision: 2, generation: 2, session: 2, attempt: 3)
        let c = try f.candidate(account: 3, revision: 1, generation: 1, session: 1, attempt: 4)
        let request = try f.request(from: b, to: .existing(a.account.reference), selection: 2, candidate: back)
        let first = SwitchGate()
        let late = Task {
            try await f.perform(back, request: request, authenticate: { input in
                await first.pause()
                return back.proof(input)
            })
        }
        await first.wait()
        _ = try await f.select(c, source: b, selection: 2, destination: .new(c.scope.accountID))
        await first.release()
        await expect(.staleGeneration) { try await late.value }

        let retry = try f.candidate(account: 1, revision: 2, generation: 2, session: 2, attempt: 5)
        let retryRequest = try f.request(from: c, to: .existing(a.account.reference), selection: 3, candidate: retry)
        let second = SwitchGate()
        let duringDrain = Task {
            try await f.perform(retry, request: retryRequest, jobs: RecordingAccountDrain(gate: second))
        }
        await second.wait()
        let invalidation = try f.plan(scope: c.scope, attempt: 6, mutations: [.upsert(.account(try c.account.advancingAccountReference()))])
        _ = try await f.owner.commit(invalidation, expectedRevision: f.revision(c.scope),
                                      proposed: f.state(c.scope, selection: 4))
        await second.release()
        await expect(.staleGeneration) { try await duringDrain.value }
        await expect(.unavailable) { try await f.owner.lease(c.scope, purpose: .portalRead) }
        let selected = try await f.selection()
        XCTAssertEqual(selected.intent.operation, invalidation.operation)
        try await f.store.close()
    }

    func testCancellationBeforePublicationAndDrainFailureLeaveSourceSelected() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let (a, b) = try await f.seedTwo()
        let back = try f.candidate(account: 1, revision: 2, generation: 2, session: 2, attempt: 3)
        let request = try f.request(from: b, to: .existing(a.account.reference), selection: 2, candidate: back)
        let barrier = SwitchGate()
        let attempt = Task {
            try await f.perform(back, request: request, jobs: RecordingAccountDrain(gate: barrier))
        }
        await barrier.wait()
        attempt.cancel()
        await barrier.release()
        await expect(.cancelled) { try await attempt.value }
        await expect(.userRejected) {
            try await f.perform(back, request: request, jobs: RecordingAccountDrain(reject: true))
        }
        let selected = try await f.selection()
        XCTAssertEqual(selected.intent.proposed.scope, b.scope.scope)
        _ = try await f.owner.lease(b.scope, purpose: .portalRead)
        try await f.store.close()
    }

    func testCancellationAfterSavePreservesCommittedReplacement() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let (a, b) = try await f.seedTwo()
        let back = try f.candidate(account: 1, revision: 2, generation: 2, session: 2, attempt: 3)
        await f.store.afterAccountSelectionSaveForTesting { withUnsafeCurrentTask { $0?.cancel() } }
        let committed = try await Task {
            try await f.select(back, source: b, selection: 2, destination: .existing(a.account.reference))
        }.value
        XCTAssertNotNil(committed.ownerCommit)
        let reopened = try await f.owner.reconcile(back.plan.operation)
        XCTAssertEqual(reopened, committed)
        let lease = try await f.owner.lease(back.scope, purpose: .portalRead)
        XCTAssertEqual(lease.reference, back.session.reference)
        try await f.store.close()
    }

    func testTransactionalFailureRollsBackBothSelectionAndTargetBindings() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let (a, b) = try await f.seedTwo()
        let back = try f.candidate(account: 1, revision: 2, generation: 2, session: 2, attempt: 3)
        await f.store.armAccountSelectionPublicationFaultForTesting(.failAfterFirstMutation)
        await expect(.persistenceFailure) {
            try await f.select(back, source: b, selection: 2, destination: .existing(a.account.reference))
        }
        let aborted = try await f.owner.reconcile(back.plan.operation)
        XCTAssertNil(aborted.ownerCommit)
        let target = try await f.owner.account(a.account.reference, scope: a.scope)
        XCTAssertEqual(target, a.account)
        let targetRevision = try await f.revision(back.scope)
        XCTAssertEqual(targetRevision.value, 0)
        _ = try await f.owner.lease(b.scope, purpose: .portalRead)
        try await f.store.close()
    }

    func testUnknownCommitAndRestartReadBackExactSelectionWithoutLiveProof() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let (a, b) = try await f.seedTwo()
        let back = try f.candidate(account: 1, revision: 2, generation: 2, session: 2, attempt: 3)
        await f.store.armAccountSelectionPublicationFaultForTesting(.unknownAfterSave)
        await expect(.unknownOutcome) {
            try await f.select(back, source: b, selection: 2, destination: .existing(a.account.reference))
        }
        await expect(.unavailable) { try await f.owner.lease(b.scope, purpose: .portalRead) }
        try await f.store.close()
        let reopened = try await BSTAccountContinuityFixture.open(storage: f.storage)
        let exact = try await reopened.owner.reconcile(back.plan.operation)
        XCTAssertNotNil(exact.ownerCommit)
        XCTAssertEqual(exact.intent.proposed.scope, back.scope.scope)
        let replay = try await reopened.owner.reconcile(back.plan.operation)
        XCTAssertEqual(replay, exact)
        let response = try await reopened.owner.restore(back.session.reference, scope: back.scope)
        XCTAssertEqual(response, .storedUnverified(back.session.reference))
        await expect(.unavailable) { try await reopened.owner.lease(back.scope, purpose: .portalRead) }
        try await reopened.store.close()
    }

    func testRestartWithUnstartedSelectionClosesOnlyExactPendingAttempt() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let (a, b) = try await f.seedTwo()
        let back = try f.candidate(account: 1, revision: 2, generation: 2, session: 2, attempt: 3)
        await f.store.armFaultForTesting(.unknownAfterSave)
        await expect(.unknownOutcome) {
            try await f.select(back, source: b, selection: 2, destination: .existing(a.account.reference))
        }
        let pending = try await f.store.configurationGenerationCheckpoint().state.pending
        XCTAssertEqual(pending?.phase, .pending)
        try await f.store.close()
        let reopened = try await BSTAccountContinuityFixture.open(storage: f.storage)
        await expect(.unavailable) { try await reopened.owner.reconcile(f.operation(4)) }
        let stopped = try await reopened.owner.reconcile(back.plan.operation)
        XCTAssertNil(stopped.ownerCommit)
        let selected = try await reopened.selection()
        XCTAssertEqual(selected.intent.proposed.scope, b.scope.scope)
        try await reopened.store.close()
    }

    func testInactiveRetirementKeepsCurrentLeaseAndRetainedAccountMaterial() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let (a, b) = try await f.seedTwo()
        let initial = try await f.owner.lease(b.scope, purpose: .portalRead)
        let attempt = f.operation(3)
        let retired = try await f.owner.retireInactiveAccount(a.account.reference, selectionRevision: 2,
                                                              operation: attempt, deadline: f.storage.deadline)
        XCTAssertEqual(retired.intent.accountSelection?.kind, .retireInactive)
        XCTAssertEqual(retired.ownerCommit?.scope, a.scope.scope)
        let selected = try await f.selection()
        XCTAssertEqual(selected.intent.proposed.scope, b.scope.scope)
        let stillLive = try await f.owner.lease(b.scope, purpose: .portalRead)
        XCTAssertEqual(initial, stillLive)
        let original = try a.account.advancingAccountReference()
        let retained = try await f.owner.account(original.reference, scope: a.scope)
        XCTAssertEqual(retained, original)
        let exact = try await f.owner.reconcile(attempt)
        XCTAssertEqual(exact, retired)
        await expect(.staleGeneration) {
            try await f.owner.retireInactiveAccount(a.account.reference, selectionRevision: 2,
                operation: f.operation(4), deadline: f.storage.deadline)
        }
        let returning = try f.candidate(account: 1, revision: 3, generation: 2, session: 2, attempt: 5)
        _ = try await f.select(returning, source: b, selection: 2, destination: .existing(original.reference))
        try await f.store.close()
    }

    func testConcurrentConfigurationCASPreventsStaleSelectionAndPendingIntentFencesSaves() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let (a, b) = try await f.seedTwo()
        let back = try f.candidate(account: 1, revision: 2, generation: 2, session: 2, attempt: 3)
        let request = try f.request(from: b, to: .existing(a.account.reference), selection: 2, candidate: back)
        let (configuration, scope, setting) = try f.configuration()
        let gate = SwitchGate()
        let suspended = Task {
            try await f.perform(back, request: request, jobs: RecordingAccountDrain(gate: gate))
        }
        await gate.wait()
        let before = try await configuration.snapshot(scope)
        let draft = try f.configurationDraft(before, setting: setting, attempt: 7, value: true)
        let change = try await configuration.preview(draft, expectedRevision: before.revision.rawValue)
        let saved = try await configuration.commit(f.authorizing(change))
        await gate.release()
        await expect(.staleGeneration) { try await suspended.value }

        let reverse = try f.configurationDraft(saved, setting: setting, attempt: 8, value: false)
        let planned = try await configuration.preview(reverse, expectedRevision: saved.revision.rawValue)
        await f.store.armFaultForTesting(.unknownAfterSave)
        await expect(.unknownOutcome) { try await f.perform(back, request: request) }
        await expect(.unavailable) { try await configuration.commit(f.authorizing(planned)) }
        let unchanged = try await configuration.snapshot(scope)
        XCTAssertEqual(unchanged, saved)
        let resolution = try await f.owner.reconcile(back.plan.operation)
        XCTAssertNil(resolution.ownerCommit)
        let current = try await f.selection()
        XCTAssertEqual(current.intent.proposed.scope, b.scope.scope)
        try await f.store.close()
    }

    func testSwitchPreservesInstalledHistorySigningIdentityAndEachProviderBinding() async throws {
        // The installed record represents history written before the M11 journal became the sole writer.
        let legacy = try await BSTAccountContinuityFixture.open(version: PrivateStore.catalogWriterSchemaVersion)
        let (a, b) = try await legacy.seedTwo()
        let aProvider = try legacy.provider(a.scope, ordinal: 1)
        let bProvider = try legacy.provider(b.scope, ordinal: 2)
        for (account, provider) in [(a, aProvider), (b, bProvider)] {
            let storageScope = try provider.scope.protectedStorageScope()
            try await legacy.seed(.provider(provider), scope: storageScope, generations: account.scope.generations,
                             attempt: account.scope.accountID == a.scope.accountID ? 6 : 7)
        }
        let identityFixture = try PST0001StoreFixture(generations: ContextGenerations(account: a.scope.generations.account))
        let signing = try identityFixture.identityReport()
        XCTAssertEqual(signing.scope, a.scope.scope)
        let binding = try IdentityKeyBindingRecord(identity: signing, keyReference: SecretRef(
            id: PST0001StoreFixture.uuid(146), owner: .identities, purpose: .signingKey,
            scope: signing.scope, generations: signing.generations, protectionClass: .signingKey))
        try await legacy.seed(.identityKeyBinding(binding), scope: signing.scope, generations: signing.generations, attempt: 8)

        let installedFixture = try PST0001StoreFixture(generations: ContextGenerations(
            account: a.scope.generations.account, session: a.scope.generations.session,
            device: DeviceGeneration(rawValue: 1)), deviceID: DeviceID(rawValue: PST0001StoreFixture.uuid(154)),
            installedBundleID: "org.example.synthetic")
        let installed = try installedFixture.installedApplication()
        try await legacy.seed(.installedApplication(installed), scope: installed.scope,
                         generations: installedFixture.generations, attempt: 9)
        try await legacy.store.close()
        let f = try await BSTAccountContinuityFixture.open(storage: legacy.storage)
        let returnToA = try f.candidate(account: 1, revision: 2, generation: 2, session: 2, attempt: 3)
        _ = try await f.select(returnToA, source: b, selection: 2, destination: .existing(a.account.reference))

        let installedAfter = try await f.store.read(owner: .appManagement, key: .installedApplication(installed.installedApplicationID),
            scope: installed.scope, generations: installedFixture.generations)
        XCTAssertEqual(installedAfter, .installedApplication(installed))
        let signingAfter = try await f.store.read(owner: .identities, key: .identity(signing.identityID),
            scope: signing.scope, generations: signing.generations)
        XCTAssertEqual(signingAfter, .identityKeyBinding(binding))
        for (account, provider) in [(a, aProvider), (b, bProvider)] {
            let providerScope = try provider.scope.protectedStorageScope()
            let persisted = try await f.store.read(owner: .anisette, key: .provider(provider.stateID),
                                                   scope: providerScope, generations: account.scope.generations)
            XCTAssertEqual(persisted, .provider(provider))
        }
        XCTAssertThrowsError(try aProvider.validate(currentScope: bProvider.scope))
        let bLease = try await f.owner.restore(b.session.reference, scope: b.scope)
        XCTAssertEqual(bLease, .invalidated(b.session.reference))
        try await f.store.close()
    }

    func testV12ReopensThroughV13AndCannotWriteThroughOldMarker() async throws {
        let storage = try PST0001StoreFixture()
        let oldSchema = try storage.makeSchema(version: PrivateStore.accountImportWriterSchemaVersion, minimumReadableVersion: 1)
        let oldStore = storage.makeStore()
        guard case .ready = try await oldStore.open(oldSchema) else { return XCTFail("V12 fixture did not open") }
        let old = BSTAccountContinuityFixture(store: oldStore, storage: storage, schema: oldSchema,
                          owner: AccountsRepository(store: oldStore, schema: oldSchema, clock: storage.clock))
        let a = try old.candidate(account: 1, revision: 1, generation: 7, session: 4, attempt: 1)
        let original = try await old.activate(a, selection: 1)
        try await oldStore.close()
        let migrated = try await BSTAccountContinuityFixture.open(storage: storage)
        let selection = try await migrated.selection()
        XCTAssertEqual(selection, original)
        let originalAccount = try await migrated.owner.account(a.account.reference, scope: a.scope)
        XCTAssertEqual(originalAccount, a.account)
        _ = try await migrated.select(
            migrated.candidate(account: 2, revision: 1, generation: 1, session: 1, attempt: 2),
            source: a, selection: 1, destination: .new(AccountID(rawValue: PST0001StoreFixture.uuid(3)))
        )
        try await migrated.store.close()

        if let writer = ProcessInfo.processInfo.environment["BYSTORE_ACC0008_V12_WRITER"] {
            let probe = Process()
            let log = Pipe()
            probe.executableURL = URL(fileURLWithPath: writer)
            probe.arguments = [storage.rootURL.path, storage.installationID.rawValue.uuidString, oldSchema.id.rawValue.uuidString]
            probe.standardOutput = log
            probe.standardError = log
            try probe.run()
            probe.waitUntilExit()
            let result = String(decoding: log.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertEqual(probe.terminationStatus, 0, result)
            XCTAssertTrue(result.contains("V12 writer rejected V13"))
        } else {
            let oldReader = storage.makeStore()
            let status = try await oldReader.open(oldSchema)
            if case .ready = status { XCTFail("V12 writer opened the V13 marker") }
            try await oldReader.close()
        }
    }

    private func expect<T: Sendable>(
        _ code: FailureCode, file: StaticString = #filePath, line: UInt = #line, _ perform: () async throws -> T
    ) async {
        do {
            _ = try await perform()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, "\(error)", file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("private-synthetic"), file: file, line: line)
        }
    }
}

struct BSTAccountContinuityFixture: Sendable {
    let store: PrivateStore
    let storage: PST0001StoreFixture
    let schema: StoreSchema
    let owner: AccountsRepository

    static func open(storage supplied: PST0001StoreFixture? = nil,
                     version: UInt32 = PrivateStore.configurationWriterSchemaVersion) async throws -> BSTAccountContinuityFixture {
        let storage = try supplied ?? PST0001StoreFixture()
        let schema = try storage.makeSchema(version: version, minimumReadableVersion: 1)
        let store = storage.makeStore()
        guard case .ready = try await store.open(schema) else { throw AccountRepositoryFailure.make(.unavailable) }
        return BSTAccountContinuityFixture(store: store, storage: storage, schema: schema,
                       owner: AccountsRepository(store: store, schema: schema, clock: storage.clock))
    }

    struct Candidate: Sendable {
        let account: AccountRecord
        let scope: AccountTeamScope
        let session: AuthenticationSessionRecord
        let membership: TeamMembershipSnapshot?
        let plan: OwnerMutationPlan

        func proof(_ request: AccountSwitchRequest) -> AccountSwitchVerification {
            AccountSwitchVerification(request: request, scope: scope, session: session, selectedMembership: membership)
        }
    }

    func identity(_ account: UInt8) throws -> VerifiedAppleAccountIdentity {
        try PST0001StoreFixture.verifiedIdentity(dsid: "11200987\(account)5")
    }

    func candidate(
        account: UInt8, revision: UInt64, generation: UInt64, session: UInt64, team: UInt64? = nil,
        attempt: UInt8, identity verified: VerifiedAppleAccountIdentity? = nil
    ) throws -> Candidate {
        let id = AccountID(rawValue: PST0001StoreFixture.uuid(1 + account))
        let accountGeneration = AccountGeneration(rawValue: generation)
        let sessionGeneration = SessionGeneration(rawValue: session)
        let teamID = team.map { _ in AppleTeamID(rawValue: "FIXTUREFREE") }
        let scope = try AccountTeamScope(installationID: storage.installationID, accountID: id,
            accountGeneration: accountGeneration, sessionGeneration: sessionGeneration,
            teamID: teamID, teamGeneration: team.map(TeamGeneration.init(rawValue:)))
        let accountScope = try Scope(installationID: storage.installationID, accountID: id)
        let point = Date(timeIntervalSince1970: 1_800_000_000)
        let verified = try verified ?? identity(account)
        let membership = try teamID.map { teamID in
            try TeamMembershipSnapshot(reference: TeamMembershipReference(
                membershipID: TeamMembershipID(rawValue: PST0001StoreFixture.uuid(20 + account)),
                accountTeam: AccountTeamKey(accountID: id, appleTeamID: teamID),
                revision: TeamMembershipRevision(rawValue: revision)), displayName: "Synthetic free team", kind: .individual,
                program: .free, fetchedAt: point)
        }
        let credential = SecretRef(id: PST0001StoreFixture.uuid(80 + attempt), owner: .accounts,
            purpose: .accountCredential, scope: accountScope, generations: ContextGenerations(account: accountGeneration),
            protectionClass: .accountCredential)
        let value = try AccountRecord(reference: AccountReference(accountID: id, revision: AccountRecordRevision(rawValue: revision),
            generation: accountGeneration), installationID: storage.installationID,
            emailLocator: AccountEmailLocator(rawValue: "private-synthetic-\(account)@example.invalid"), displayName: nil,
            verifiedIdentity: verified, status: .verified, selectedMembership: membership?.reference,
            credentialReference: credential)
        let token = SecretRef(id: PST0001StoreFixture.uuid(100 + attempt), owner: .accounts, purpose: .accountCredential,
            scope: accountScope, generations: ContextGenerations(account: accountGeneration, session: sessionGeneration),
            protectionClass: .accountCredential)
        let record = try AuthenticationSessionRecord(reference: SessionReference(
            sessionID: SessionID(rawValue: PST0001StoreFixture.uuid(120 + attempt)),
            accountID: id, accountGeneration: accountGeneration, sessionGeneration: sessionGeneration,
            providerPolicy: ProviderPolicyReference(providerID: ProviderID(rawValue: "provider-\(account)"),
                                                    revision: ProviderConfigurationRevision(rawValue: 1))),
            verifiedIdentity: verified, credentialReference: token, installationID: storage.installationID,
            acquiredAt: point, lastAcceptedAt: point, expiryEvidence: .unknown)
        var mutations: [OwnerStoreMutation] = [.upsert(.account(value)), .upsert(.session(record))]
        if let membership { mutations.append(.upsert(.teamMembership(membership))) }
        return Candidate(account: value, scope: scope, session: record, membership: membership,
                         plan: try plan(scope: scope, attempt: attempt, mutations: mutations))
    }

    func operation(_ attempt: UInt8) -> OperationIdentity {
        OperationIdentity(operationID: OperationID(rawValue: PST0001StoreFixture.uuid(160 + attempt)),
                          attemptID: AttemptID(rawValue: PST0001StoreFixture.uuid(180 + attempt)))
    }

    func plan(scope: AccountTeamScope, attempt: UInt8, mutations: [OwnerStoreMutation]) throws -> OwnerMutationPlan {
        try OwnerMutationPlan(id: PST0001StoreFixture.uuid(200 + attempt), owner: .accounts, operation: operation(attempt),
            scope: scope.scope, generations: scope.generations, deadline: storage.deadline, mutations: mutations)
    }

    func state(_ scope: AccountTeamScope, selection: UInt64) -> ConfigurationGenerationOwnerState {
        ConfigurationGenerationOwnerState(scope: scope.scope, generations: scope.generations, ownerRevision: selection)
    }

    func revision(_ scope: AccountTeamScope) async throws -> StoreRevision {
        try await store.revision(for: scope.scope, generations: scope.generations)
    }

    func request(from source: Candidate, to destination: AccountSwitchDestination, selection: UInt64, candidate: Candidate,
                 policy: DrainPolicy = .waitForSafeBoundary) throws -> AccountSwitchRequest {
        try AccountSwitchRequest(operation: candidate.plan.operation, source: source.account.reference, sourceScope: source.scope,
                                 destination: destination, selectionRevision: selection, policy: policy, deadline: candidate.plan.deadline)
    }

    func activate(_ candidate: Candidate, selection: UInt64) async throws -> ConfigurationGenerationReceipt {
        try await owner.commitAuthenticatedSession(candidate.plan, expectedRevision: revision(candidate.scope),
            proposed: state(candidate.scope, selection: selection), scope: candidate.scope) { candidate.session }
    }

    func select(_ candidate: Candidate, source: Candidate, selection: UInt64,
                destination: AccountSwitchDestination) async throws -> ConfigurationGenerationReceipt {
        let command = try request(from: source, to: destination, selection: selection, candidate: candidate)
        return try await perform(candidate, request: command)
    }

    func perform(_ candidate: Candidate, request: AccountSwitchRequest, jobs: any AccountSwitchDrainPort = RecordingAccountDrain(),
                 authenticate: (@Sendable (AccountSwitchRequest) async throws -> AccountSwitchVerification)? = nil)
        async throws -> ConfigurationGenerationReceipt {
        try await owner.switchAccount(request, plan: candidate.plan, expectedRevision: revision(candidate.scope),
            proposed: state(candidate.scope, selection: request.selectionRevision + 1), scope: candidate.scope, jobs: jobs,
            authenticate: authenticate ?? { candidate.proof($0) })
    }

    func configuration() throws -> (ConfigurationRepository, SettingScope, SettingID) {
        let id = try SettingID(M09Settings.set038)
        let scope = try SettingScope(installationID: storage.installationID)
        let settings = try M09Settings.configurationSchema()
        return (ConfigurationRepository(store: store, schema: schema, settingSchema: settings,
            currentGenerations: ContextGenerations(), clock: storage.clock,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: ContextGenerations()],
                                                                       clock: storage.clock)), scope, id)
    }

    func authorizing(_ plan: ChangePlan) throws -> ChangePlan {
        guard plan.requiresExplicitAuthorization else { return plan }
        let context = plan.validation.context
        let attempt = AttemptID(rawValue: plan.id)
        let request = try DecisionRequest(id: DecisionID(rawValue: UUID()), operationID: context.operationID,
            attemptID: attempt, generations: context.generations, deadline: storage.deadline, choices: [.approve, .reject])
        let answer = DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: attempt,
                                    generations: request.generations, choice: .approve)
        let authorization = try ConfigurationChangeAuthorization(plan: plan, request: request, answer: answer,
            validationContext: DecisionValidationContext(operationID: context.operationID, attemptID: attempt,
                                                         generations: context.generations),
            at: storage.clock.now(), expiresAt: Date(timeIntervalSinceNow: 30))
        return try plan.authorizing(authorization, at: Date())
    }

    func configurationDraft(_ base: ConfigSnapshot, setting: SettingID, attempt: UInt8, value: Bool) throws -> ConfigDraft {
        let context = try FrozenContext(operationID: operation(attempt).operationID, scope: base.scope.identity,
            configurationRevision: base.revision, generations: ContextGenerations(),
            deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)), interactionPolicy: .foreground)
        return try ConfigDraft(scope: base.scope, baseSnapshotID: base.id, context: context,
            changes: [.set(SettingValue(boolean: value), for: SettingIdentity(id: setting, scope: base.scope))])
    }

    func provider(_ account: AccountTeamScope, ordinal: UInt8) throws -> ProviderStateSnapshot {
        let scope = ProviderScope(installationID: account.installationID, owner: .account(account.accountID),
            revision: ProviderRevision(providerID: ProviderID(rawValue: "shared-provider"),
                configurationRevision: ProviderConfigurationRevision(rawValue: 1),
                generation: ProviderGeneration(rawValue: UInt64(ordinal))))
        let reference = try SecretRef(id: PST0001StoreFixture.uuid(140 + ordinal), owner: .anisette, purpose: .providerState,
            scope: scope.protectedStorageScope(), generations: account.generations, protectionClass: .providerState)
        return try ProviderStateSnapshot(stateID: ProviderStateID(rawValue: PST0001StoreFixture.uuid(144 + ordinal)),
            scope: scope, revision: ProviderStateRevision(rawValue: 1), provisioningStatus: .ready,
            adiIdentifierReference: nil, adiBlobReference: reference, libraryManifestDigest: nil,
            protectedGenerations: account.generations)
    }

    func seed(_ record: OwnerStoreRecord, scope: Scope, generations: ContextGenerations, attempt: UInt8) async throws {
        let plan = try OwnerMutationPlan(id: PST0001StoreFixture.uuid(200 + attempt), owner: record.owner,
            operation: operation(attempt), scope: scope, generations: generations, deadline: storage.deadline,
            mutations: [.upsert(record)])
        let expected = try await store.revision(for: scope, generations: generations)
        _ = try await store.commit(.ownerChanges(plan), expectedRevision: expected)
    }

    func selection() async throws -> ConfigurationGenerationReceipt {
        let checkpoint = try await store.configurationGenerationCheckpoint()
        return try XCTUnwrap(checkpoint.committedReceipts.first { $0.intent.registration.owner == .accounts })
    }

    func seedTwo() async throws -> (Candidate, Candidate) {
        let a = try candidate(account: 1, revision: 1, generation: 1, session: 1, attempt: 1)
        let b = try candidate(account: 2, revision: 1, generation: 1, session: 1, attempt: 2)
        _ = try await activate(a, selection: 1)
        _ = try await select(b, source: a, selection: 1, destination: .new(b.scope.accountID))
        return (a, b)
    }
}

private actor RecordingAccountDrain: AccountSwitchDrainPort {
    private var requests: [AccountSwitchRequest] = []
    private let frozen: FrozenContext?
    private let gate: SwitchGate?
    private let reject: Bool

    init(frozen: FrozenContext? = nil, gate: SwitchGate? = nil, reject: Bool = false) {
        self.frozen = frozen
        self.gate = gate
        self.reject = reject
    }

    func withDrainedAccountJobs<Result: Sendable>(
        _ request: AccountSwitchRequest, _ commit: @Sendable () async throws -> Result
    ) async throws -> Result {
        requests.append(request)
        if let gate { await gate.pause() }
        if reject { throw AccountRepositoryFailure.make(.userRejected, operation: request.operation) }
        return try await commit()
    }

    func observations() -> (requests: [AccountSwitchRequest], frozen: FrozenContext?) { (requests, frozen) }
}

private actor SwitchGate {
    private var pauseContinuation: CheckedContinuation<Void, Never>?
    private var waitContinuation: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { continuation in
            pauseContinuation = continuation
            waitContinuation?.resume()
            waitContinuation = nil
        }
    }

    func wait() async {
        if pauseContinuation == nil {
            await withCheckedContinuation { waitContinuation = $0 }
        }
    }

    func release() {
        pauseContinuation?.resume()
        pauseContinuation = nil
    }
}

extension BSTACC0008Tests {
    func testLogoutUnselectionRetainsOwnersAcrossReopenAndRequiresFreshAuthentication() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let (a, b) = try await f.seedTwo()
        let provider = try f.provider(b.scope, ordinal: 3)
        let providerScope = try provider.scope.protectedStorageScope()
        try await f.seed(.provider(provider), scope: providerScope, generations: b.scope.generations, attempt: 9)
        let signingFixture = try PST0001StoreFixture(generations: ContextGenerations(account: b.scope.generations.account))
        let template = try signingFixture.identityReport()
        let signing = try IdentityReport(identityID: template.identityID, signingKey: template.signingKey,
            keyOwner: .account(b.scope.accountID), scope: b.scope.scope, generations: template.generations,
            revision: template.revision, lifecycleStatus: template.lifecycleStatus, keyAvailability: template.keyAvailability,
            keyCorrespondence: template.keyCorrespondence, certificate: template.certificate,
            profileMembership: template.profileMembership, observedAt: template.observedAt)
        let binding = try IdentityKeyBindingRecord(identity: signing, keyReference: SecretRef(
            id: PST0001StoreFixture.uuid(146), owner: .identities, purpose: .signingKey,
            scope: signing.scope, generations: signing.generations, protectionClass: .signingKey))
        try await f.seed(.identityKeyBinding(binding), scope: signing.scope, generations: signing.generations, attempt: 8)

        let operation = f.operation(10)
        let frozen = try await f.owner.prepareLogout(b.account.reference, operation: operation, deadline: f.storage.deadline)
        let request = AccountLogoutRequest(context: frozen, retention: logoutRetention)
        let decisions = LogoutDecisions()
        let receipt = try await f.owner.commitUnselection(request, decisions: decisions)
        let recorded = await decisions.recorded
        XCTAssertEqual(recorded?.logout, request)
        XCTAssertEqual(receipt.intent.accountSelection?.logout?.retention, request.retention)
        XCTAssertNil(receipt.intent.proposed.scope.accountID)
        XCTAssertEqual(receipt.intent.proposed.ownerRevision, 3)
        XCTAssertEqual(receipt.ownerCommit?.scope, b.scope.scope)
        XCTAssertEqual(receipt.ownerCommit?.generations.account, AccountGeneration(rawValue: 2))
        XCTAssertEqual(receipt.ownerCommit?.generations.session, SessionGeneration(rawValue: 2))
        await expect(.unavailable) { try await f.owner.lease(b.scope, purpose: .portalRead) }
        await expect(.staleGeneration) { try await f.owner.commitUnselection(request, decisions: decisions) }
        try await f.store.close()

        let reopened = try await BSTAccountContinuityFixture.open(storage: f.storage)
        let exact = try await reopened.owner.reconcile(operation)
        XCTAssertEqual(exact, receipt)
        let restored = try await reopened.owner.restore(b.session.reference, scope: b.scope)
        XCTAssertEqual(restored, .invalidated(b.session.reference))
        let providerAfter = try await reopened.store.read(owner: .anisette, key: .provider(provider.stateID),
            scope: providerScope, generations: b.scope.generations)
        XCTAssertEqual(providerAfter, .provider(provider))
        let signingAfter = try await reopened.store.read(owner: .identities, key: .identity(signing.identityID),
            scope: signing.scope, generations: signing.generations)
        XCTAssertEqual(signingAfter, .identityKeyBinding(binding))
        let priorAccount = try await reopened.owner.account(a.account.reference, scope: a.scope)
        XCTAssertEqual(priorAccount, a.account)
        let signedOut = try b.account.signedOut(in: AccountGeneration(rawValue: 2))
        let signedOutScope = try AccountTeamScope(scope: b.scope.scope, generations: XCTUnwrap(receipt.ownerCommit?.generations))
        let retainedAccount = try await reopened.owner.account(signedOut.reference, scope: signedOutScope)
        XCTAssertEqual(retainedAccount, signedOut)
        XCTAssertNil(retainedAccount?.credentialReference)

        let stale = try reopened.candidate(account: 2, revision: 3, generation: 2, session: 2, attempt: 11)
        await expect(.staleGeneration) { try await reopened.activate(stale, selection: 4) }
        let fresh = try reopened.candidate(account: 2, revision: 3, generation: 3, session: 3, attempt: 12)
        _ = try await reopened.activate(fresh, selection: 4)
        await expect(.staleGeneration) { try await reopened.owner.commitUnselection(request, decisions: decisions) }
        let newLease = try await reopened.owner.lease(fresh.scope, purpose: .portalRead)
        XCTAssertEqual(newLease.reference, fresh.session.reference)
        let other = try reopened.candidate(account: 1, revision: 2, generation: 2, session: 2, attempt: 13)
        _ = try await reopened.select(other, source: fresh, selection: 4, destination: .existing(a.account.reference))
        try await reopened.store.close()
    }

    func testLogoutRejectsDifferentSessionAndAConfigurationCommitDuringConsent() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let a = try f.candidate(account: 1, revision: 1, generation: 1, session: 1, attempt: 1)
        _ = try await f.activate(a, selection: 1)
        let frozen = try await f.owner.prepareLogout(a.account.reference, operation: f.operation(3), deadline: f.storage.deadline)
        let request = AccountLogoutRequest(context: frozen, retention: logoutRetention)
        let wrongAnswer = LogoutDecisions(answerGenerations: ContextGenerations(account: a.scope.generations.account,
                                                                                session: SessionGeneration(rawValue: 2)))
        await expect(.userRejected) { try await f.owner.commitUnselection(request, decisions: wrongAnswer) }

        let gate = SwitchGate()
        let approval = LogoutDecisions(gate: gate)
        let suspended = Task { try await f.owner.commitUnselection(request, decisions: approval) }
        await gate.wait()
        let (configuration, scope, setting) = try f.configuration()
        let base = try await configuration.snapshot(scope)
        let draft = try f.configurationDraft(base, setting: setting, attempt: 7, value: true)
        let change = try await configuration.preview(draft, expectedRevision: base.revision.rawValue)
        let result = try await configuration.commit(f.authorizing(change))
        XCTAssertEqual(result.revision.rawValue, base.revision.rawValue + 1)
        await gate.release()
        await expect(.staleGeneration) { try await suspended.value }
        let selection = try await f.selection()
        XCTAssertEqual(selection.intent.proposed.scope, a.scope.scope)
        _ = try await f.owner.lease(a.scope, purpose: .portalRead)
        try await f.store.close()
    }

    func testLogoutRollbackAndUnknownOutcomeReconcileTheExactAttempt() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let a = try f.candidate(account: 1, revision: 1, generation: 1, session: 1, attempt: 1)
        _ = try await f.activate(a, selection: 1)
        let failed = try await f.owner.prepareLogout(a.account.reference, operation: f.operation(2), deadline: f.storage.deadline)
        await f.store.armAccountSelectionPublicationFaultForTesting(.failAfterFirstMutation)
        await expect(.persistenceFailure) {
            try await f.owner.commitUnselection(AccountLogoutRequest(context: failed, retention: logoutRetention),
                                                decisions: LogoutDecisions())
        }
        let rejected = try await f.owner.reconcile(failed.operation)
        XCTAssertNil(rejected.ownerCommit)
        let selected = try await f.owner.account(a.account.reference, scope: a.scope)
        XCTAssertEqual(selected, a.account)

        let uncertain = try await f.owner.prepareLogout(a.account.reference, operation: f.operation(3), deadline: f.storage.deadline)
        await f.store.armAccountSelectionPublicationFaultForTesting(.unknownAfterSave)
        await expect(.unknownOutcome) {
            try await f.owner.commitUnselection(AccountLogoutRequest(context: uncertain, retention: logoutRetention),
                                                decisions: LogoutDecisions())
        }
        await expect(.unavailable) { try await f.owner.lease(a.scope, purpose: .portalRead) }
        try await f.store.close()
        let reopened = try await BSTAccountContinuityFixture.open(storage: f.storage)
        let reconciled = try await reopened.owner.reconcile(uncertain.operation)
        XCTAssertNotNil(reconciled.ownerCommit)
        XCTAssertNil(reconciled.intent.proposed.scope.accountID)
        let recovery = try await reopened.owner.reconcile(uncertain.operation)
        XCTAssertEqual(recovery, reconciled)
        try await reopened.store.close()
    }

    private var logoutRetention: LogoutRetention {
        LogoutRetention(signingIdentities: .retainWithinOwnerScope, providerState: .retainWithinOwnerScope,
                        anisetteHeaders: .remove, sideSignHeaders: .retainWithinOwnerScope)
    }
}

private actor LogoutDecisions: DecisionPort {
    let gate: SwitchGate?
    let answerGenerations: ContextGenerations?
    private(set) var recorded: AccountLogoutConsentPrompt?

    init(gate: SwitchGate? = nil, answerGenerations: ContextGenerations? = nil) {
        self.gate = gate
        self.answerGenerations = answerGenerations
    }

    func request(_ prompt: AccountLogoutConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        recorded = prompt
        if let gate { await gate.pause() }
        return try await request(prompt.request, interaction: interaction)
    }

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                       generations: answerGenerations ?? request.generations, choice: .approve)
    }
}

extension BSTACC0008Tests {
    func testProviderLogicalKeyRejectsDuplicateWithoutDisplacingOriginal() async throws {
        let f = try await BSTAccountContinuityFixture.open()
        let previous = try f.storage.providerRecord()
        let duplicate = try ProviderStateSnapshot(
            stateID: ProviderStateID(rawValue: PST0001StoreFixture.uuid(65)),
            scope: previous.scope, revision: previous.revision, provisioningStatus: .unprovisioned,
            adiIdentifierReference: nil, adiBlobReference: nil, libraryManifestDigest: nil,
            protectedGenerations: previous.protectedGenerations
        )
        XCTAssertEqual(previous.scope.stateKey, duplicate.scope.stateKey)
        XCTAssertNotEqual(previous.stateID, duplicate.stateID)
        let storedScope = try previous.scope.protectedStorageScope()
        let generations = previous.protectedGenerations
        try await f.seed(.provider(previous), scope: storedScope, generations: generations, attempt: 9)
        await expect(.duplicateIdentity) {
            try await f.seed(.provider(duplicate), scope: storedScope, generations: generations, attempt: 10)
        }
        let first = try await f.store.readHistorical(
            owner: .anisette, key: .provider(previous.stateID), scope: storedScope, generations: generations
        )
        let second = try await f.store.readHistorical(
            owner: .anisette, key: .provider(duplicate.stateID), scope: storedScope, generations: generations
        )
        XCTAssertNotNil(first)
        XCTAssertNil(second)
        try await f.store.close()
    }

    func testAdmittedDeviceGenerationAdvancesStableRowAndRejectsRegression() async throws {
        // This scenario qualifies the pre-M10-lifecycle writer. BSTDEV0001Tests
        // exercises the V17 repository and rejects the old admission shape there.
        let f = try await BSTAccountContinuityFixture.open(version: PrivateStore.providerResetWriterSchemaVersion)
        let device = DeviceID(rawValue: PST0001StoreFixture.uuid(76))
        let install = try Scope(installationID: f.storage.installationID)
        let scope = try Scope(installationID: f.storage.installationID, deviceID: device)
        let before = ContextGenerations(device: DeviceGeneration(rawValue: 1), pairing: PairingGeneration(rawValue: 1))
        let after = ContextGenerations(device: DeviceGeneration(rawValue: 2), pairing: PairingGeneration(rawValue: 1))
        let digest = try SHA256Digest(bytes: Data(repeating: 0x43, count: 32))
        let peer = PairingPeerBinding(
            deviceID: device, protocolKind: .remotePairing,
            liveIdentifier: try DevicePeerIdentifier("synthetic-peer"),
            publicKeyFingerprint: PublicKeyFingerprint(digest: digest)
        )
        let record = try DeviceIdentitySnapshot(
            peer: peer, model: "Synthetic Device", productType: "iPhone99,1", operatingSystemBuild: "23A100",
            evidence: RedactedEvidence(level: .cryptographicallyVerified, expectedDigest: digest, actualDigest: digest)
        )
        let initial = ConfigurationGenerationOwnerState(scope: install, generations: ContextGenerations(), ownerRevision: 0)
        let first = ConfigurationGenerationOwnerState(scope: scope, generations: before, ownerRevision: 1)
        let second = ConfigurationGenerationOwnerState(scope: scope, generations: after, ownerRevision: 2)
        let authority = ContinuityDeviceReadback(
            store: f.store,
            registration: ConfigurationGenerationRegistration(
                owner: .devices, authorityID: f.schema.id.rawValue, instanceID: PST0001StoreFixture.uuid(75)
            ),
            initial: initial,
            observation: digest.hex
        )
        let token = try await f.store.registerConfigurationGenerationAuthority(authority)
        let firstDispatch = try await deviceDispatch(f, authority: authority, token: token, from: initial, to: first, attempt: 11)
        let firstBatch = try deviceBatch(f, record: record, state: first, attempt: 11)
        let firstRevision = try await f.store.revision(for: scope, generations: before)
        let firstCommit = try await f.store.commitConfigurationGenerationOwner(firstBatch, expectedRevision: firstRevision, dispatch: firstDispatch)
        XCTAssertEqual(firstCommit.certainty, .confirmed)
        let firstReceipt = try await f.store.reconcileConfigurationGenerationTransition(firstDispatch.intent, registrationToken: token)
        XCTAssertNotNil(firstReceipt.ownerCommit)

        let secondDispatch = try await deviceDispatch(f, authority: authority, token: token, from: first, to: second, attempt: 12)
        let secondBatch = try deviceBatch(f, record: record, state: second, attempt: 12)
        let secondRevision = try await f.store.revision(for: scope, generations: after)
        let advanced = try await f.store.commitConfigurationGenerationOwner(secondBatch, expectedRevision: secondRevision, dispatch: secondDispatch)
        XCTAssertEqual(advanced.certainty, .confirmed)
        let exact = try await f.store.reconcileConfigurationGenerationTransition(secondDispatch.intent, registrationToken: token)
        XCTAssertNotNil(exact.ownerCommit)
        XCTAssertEqual(exact.intent.proposed, second)
        let current = try await f.store.read(owner: .devices, key: .device(device), scope: scope, generations: after)
        XCTAssertEqual(current, .device(record))
        let regressed = ConfigurationGenerationOwnerState(scope: scope, generations: before, ownerRevision: 3)
        await expect(.invalidInput) {
            try await deviceDispatch(f, authority: authority, token: token, from: second, to: regressed, attempt: 13)
        }
        try await f.store.close()
    }

    private func deviceDispatch(
        _ f: BSTAccountContinuityFixture, authority: ContinuityDeviceReadback, token: UUID,
        from previous: ConfigurationGenerationOwnerState, to proposed: ConfigurationGenerationOwnerState, attempt: UInt8
    ) async throws -> ConfigurationGenerationDispatch {
        let checkpoint = try await f.store.configurationGenerationCheckpoint()
        let intent = ConfigurationGenerationIntent(
            schemaID: f.schema.id.rawValue, writerVersion: f.schema.version, registration: authority.registration,
            operation: f.operation(attempt), previous: previous, proposed: proposed,
            expectedStoreRevision: checkpoint.storeRevision.value, expectedAdmissionRevision: checkpoint.state.admissionRevision
        )
        let preparation = try await f.store.beginConfigurationGenerationTransition(
            intent, registrationToken: token, deadline: f.storage.deadline
        )
        return try await f.store.dispatchConfigurationGenerationTransition(preparation)
    }

    private func deviceBatch(
        _ f: BSTAccountContinuityFixture, record: DeviceIdentitySnapshot, state: ConfigurationGenerationOwnerState, attempt: UInt8
    ) throws -> OwnerMutationBatch {
        .ownerChanges(try OwnerMutationPlan(
            id: PST0001StoreFixture.uuid(200 + attempt), owner: .devices, operation: f.operation(attempt),
            scope: state.scope, generations: state.generations, deadline: f.storage.deadline, mutations: [.upsert(.device(record))]
        ))
    }
}

private struct ContinuityDeviceReadback: ConfigurationGenerationOwnerAuthority {
    let store: PrivateStore
    let registration: ConfigurationGenerationRegistration
    let initial: ConfigurationGenerationOwnerState
    let observation: String

    func readback(of intent: ConfigurationGenerationIntent) async throws -> ConfigurationGenerationReadback {
        guard intent.registration == registration else { return .unavailable }
        let checkpoint = try await store.configurationGenerationCheckpoint()
        if let pending = checkpoint.state.pending, pending.intent == intent,
           let commit = pending.ownerCommit {
            return try .committed(intentDigest: intent.digest(), state: intent.proposed, witness: commit,
                                  observationDigest: observation)
        }
        let previous = checkpoint.committedReceipts.first { $0.intent.registration == registration }?.intent.proposed ?? initial
        return try .notStarted(intentDigest: intent.digest(), state: previous, observationDigest: observation)
    }
}
