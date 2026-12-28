@_spi(PrivateStore) import ByStoreDomain
import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTNTF0007Tests: XCTestCase {
    func testFreshInstallAndUpdatePresentOnlyTheExactCommittedSlot() async throws {
        for kind in [OperationKind.install, .update] {
            let f = try InstallResultFixture(kind: kind)
            let committed = try f.committed()
            let request = try f.request()
            let view = f.viewer(committed)
            let result = try await view.result(request)
            let repeated = try await view.result(request)
            XCTAssertEqual(result, repeated)
            XCTAssertEqual(result.kind, kind)
            XCTAssertEqual(result.operation.operationID, f.plan.operationID)
            XCTAssertEqual(result.operation.attemptID, f.attempt)
            XCTAssertEqual(result.revision, committed.snapshot.revision)
            guard case .committed(let binding) = result.state else { return XCTFail("Expected committed install result") }
            XCTAssertEqual(binding.installedApplicationID, f.installedID)
            XCTAssertEqual(binding.key, f.slot)
            XCTAssertEqual(binding.revision.rawValue, 5)
            XCTAssertFalse(String(reflecting: result).contains(f.slot.effectiveBundleID.rawValue))
        }
    }

    func testCatalogInstallCannotAttributeAnotherSourcesRecordToTheRequestedInstall() async throws {
        let f = try InstallResultFixture(kind: .install)
        let foreign = try f.committed(recordSource: .init(UUID()))
        await expect(.staleGeneration) {
            _ = try await f.viewer(foreign).result(f.request())
        }
        let differentOriginal = try f.committed(originalBundle: .init("example.foreign-catalog"))
        await expect(.staleGeneration) {
            _ = try await f.viewer(differentOriginal).result(f.request())
        }
    }

    func testUpdateCannotPromoteAReplacementIdentityOrOlderRevision() async throws {
        let f = try InstallResultFixture(kind: .update)
        let replaced = try f.committed(installedID: .init(UUID()))
        await expect(.staleGeneration) {
            _ = try await f.viewer(replaced).result(f.request())
        }
        let unchanged = try f.committed(recordRevision: 4)
        await expect(.staleGeneration) {
            _ = try await f.viewer(unchanged).result(f.request())
        }
        let foreignSlot = InstalledApplicationKey(deviceID: f.slot.deviceID,
            effectiveBundleID: .init("example.private-other-slot"))
        await expect(.staleGeneration) {
            _ = try await f.viewer(f.committed(recordKey: foreignSlot)).result(f.request())
        }
    }

    func testTransportAcknowledgementAndMissingJournalReceiptDoNotPublishSuccess() async throws {
        let f = try InstallResultFixture(kind: .update)
        let acknowledged = try f.acknowledged()
        let current = try await f.viewer(.init(snapshot: acknowledged.snapshot)).result(f.request())
        XCTAssertEqual(current.state, .inProgress(.running))
        let terminal = try f.committed()
        let missing = try await f.viewer(.init(snapshot: terminal.snapshot)).result(f.request())
        XCTAssertEqual(missing.state, .recoveryRequired(.commitOutcomeUnknown))

        let claim = try f.committed(evidence: .serviceAcknowledged)
        let onlyClaimed = try await f.viewer(claim).result(f.request())
        XCTAssertEqual(onlyClaimed.state, .recoveryRequired(.restoreStateUncertain))
    }

    func testPartialAndUnknownEffectsKeepTheOriginalOperationForRecovery() async throws {
        let f = try InstallResultFixture(kind: .install)
        for partial in [true, false] {
            let snapshot = try f.recovering(partial: partial)
            let result = try await f.viewer(.init(snapshot: snapshot)).result(f.request())
            XCTAssertEqual(result.state, .recoveryRequired(partial ? .partialEffect : .effectOutcomeUnknown))
            XCTAssertEqual(result.operation.operationID, f.plan.operationID)
            XCTAssertEqual(result.operation.attemptID, f.attempt)
            XCTAssertEqual(result.revision, snapshot.revision)
        }
    }

    func testMismatchedAttemptAndOlderObservationAreRejected() async throws {
        let f = try InstallResultFixture(kind: .install)
        let otherAttempt = AttemptID(UUID())
        let old = try f.committed(attempt: otherAttempt)
        await expect(.staleGeneration) {
            _ = try await f.viewer(old).result(f.request())
        }
        let current = try f.committed()
        let wrongReceipt = InstallUpdateResults.Readback(snapshot: current.snapshot, outcomeReceipt: old.outcomeReceipt)
        await expect(.staleGeneration) {
            _ = try await f.viewer(wrongReceipt).result(f.request())
        }
        let required = EventSequence(rawValue: current.snapshot.revision.rawValue + 1)
        await expect(.staleGeneration) {
            _ = try await f.viewer(current).result(f.request(minimumRevision: required))
        }
    }

    func testCancelledFailedAndUnreadableResultsDoNotChangeTheOriginalOperation() async throws {
        let f = try InstallResultFixture(kind: .install)
        let running = try f.running()
        let failure = Failure.normalized(NSError(domain: "PRIVATE-INSTALL-RESULT-DIAGNOSTIC", code: 701),
            as: .init(domain: .application, code: .backendFailure, phase: .observing, retry: .newAttempt,
                effectCertainty: .unavailable, recoveryAction: .startNewAttempt), scope: f.scope)
        let failed = try f.transition(running, to: .failed, evidence: .knownFailure(failure)).snapshot
        let result = try await f.viewer(.init(snapshot: failed)).result(f.request())
        XCTAssertEqual(result.state, .failed(.backendFailure))
        XCTAssertFalse(String(describing: result).contains("PRIVATE-INSTALL-RESULT-DIAGNOSTIC"))
        let initial = try f.initial()
        let cancelled = try f.transition(initial, to: .cancelled, evidence: .cancelledBeforeStart).snapshot
        let stopped = try await f.viewer(.init(snapshot: cancelled)).result(f.request())
        XCTAssertEqual(stopped.state, .cancelled)

        let storageError = InstallUpdateResults(clock: InstallResultClock(nowValue: 10),
            readCurrent: { ($0, f.generations) },
            readOwner: { _ in throw NSError(domain: "PRIVATE-INSTALL-RESULT-DIAGNOSTIC", code: 702) })
        await expect(.unavailable) {
            _ = try await storageError.result(f.request())
        }
    }

    func testCurrentScopeAndGenerationAreRevalidatedAfterTheOwnerRead() async throws {
        let f = try InstallResultFixture(kind: .update)
        let result = try f.committed()
        let authority = InstallResultAuthority(generations: f.generations)
        let workflow = InstallUpdateResults(clock: InstallResultClock(nowValue: 10),
            readCurrent: { scope in (scope, await authority.generations) },
            readOwner: { _ in
                await authority.displace()
                return result
            })
        await expect(.staleGeneration) {
            _ = try await workflow.result(f.request())
        }
        let alien = try InstallResultFixture(kind: .update)
        let wrongScope = InstallUpdateResults(clock: InstallResultClock(nowValue: 10),
            readCurrent: { _ in (alien.scope, alien.generations) }, readOwner: { _ in result })
        await expect(.staleGeneration) {
            _ = try await wrongScope.result(f.request())
        }
    }

    func testReadDeadlineAndCancellationDoNotTurnIntoOutcome() async throws {
        let f = try InstallResultFixture(kind: .install)
        let result = try f.committed()
        let past = MonotonicDeadline(instant: .init(uptimeNanoseconds: 10))
        await expect(.deadlineExceeded) {
            _ = try await f.viewer(result).result(f.request(deadline: past))
        }
        let workflow = InstallUpdateResults(clock: InstallResultClock(nowValue: 10),
            readCurrent: { ($0, f.generations) }, readOwner: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return result
            })
        let task = Task { try await workflow.result(f.request()) }
        await expect(.cancelled) { _ = try await task.value }
        let historical = f.viewer(result, clock: InstallResultClock(nowValue: 100))
        let report = try await historical.result(f.request(deadline: .init(instant: .init(uptimeNanoseconds: 120))))
        guard case .committed = report.state else { return XCTFail("A fresh read can present an older committed result") }
    }

    func testReadOfAdmittedOperationThroughM17DoesNotPublishOrAlterItsJournal() async throws {
        let storage = try ArtifactRepositoryFixture()
        defer { storage.cleanup() }
        let f = try InstallResultFixture(kind: .install, installation: storage.installation)
        let store = try await storage.open()
        let journal = OperationJournalStore(store: store, schema: storage.schema)
        let initial = try f.initial()
        let admitted = try await journal.journal(.admit(plan: f.plan, initialSnapshot: initial), owner: .appManagement)
        let reader = InstallUpdateResults(clock: InstallResultClock(nowValue: 10),
            readCurrent: { ($0, f.generations) }, readOwner: { request in
                let read = try await journal.journal(.read(request.plan.operationID,
                    scope: f.scope, generations: f.generations, after: .init(rawValue: 0)), owner: .appManagement)
                guard case .snapshot(let current) = read.outcome else { throw CocoaError(.fileReadCorruptFile) }
                return .init(snapshot: current)
            })
        let result = try await reader.result(f.request())
        XCTAssertEqual(result.state, .inProgress(.created))
        let after = try await journal.journal(.read(f.plan.operationID, scope: f.scope, generations: f.generations,
            after: .init(rawValue: 0)), owner: .appManagement)
        XCTAssertEqual(after.revision, admitted.revision)
        XCTAssertEqual(after.outcome, .snapshot(initial))
        try await store.close()
    }

    private func expect(_ code: FailureCode, _ body: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected typed outcome failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("PRIVATE-INSTALL-RESULT-DIAGNOSTIC"), file: file, line: line)
        }
    }
}

private struct InstallResultFixture: Sendable {
    let source = SourceID(UUID())
    let original = OriginalBundleID("example.private-catalog.bundle")
    let installedID = InstalledAppID(UUID())
    let attempt = AttemptID(UUID())
    let slot: InstalledApplicationKey
    let scope: Scope
    let generations = ContextGenerations(device: .init(rawValue: 2), pairing: .init(rawValue: 3))
    let wall = Date(timeIntervalSince1970: 100)
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 80))
    let now = MonotonicInstant(uptimeNanoseconds: 10)
    let plan: OperationPlan
    let digest: SHA256Digest

    init(kind: OperationKind, installation: InstallationID = .init(UUID())) throws {
        slot = InstalledApplicationKey(deviceID: .init(UUID()), effectiveBundleID: .init("example.private-install-slot"))
        scope = try Scope(installationID: installation, deviceID: slot.deviceID,
            appID: kind == .install ? .catalog(.init(sourceID: source, originalBundleID: original)) : .installed(slot),
            sourceID: source)
        let context = try FrozenContext(operationID: .init(UUID()), scope: scope, configurationRevision: .init(rawValue: 1),
            generations: generations, deadline: .init(instant: wall.addingTimeInterval(30)), interactionPolicy: .foreground)
        digest = try SHA256Digest(bytes: Data(repeating: 3, count: 32))
        plan = try OperationPlan(kind: kind, context: context, requestID: .init(UUID()),
            version: .init(revision: 1, digest: digest), deadline: deadline)
    }

    func request(minimumRevision: EventSequence = .init(rawValue: 0),
                 deadline: MonotonicDeadline? = nil) throws -> InstallUpdateResults.Request {
        let previous: InstalledApplicationRevisionBinding? = plan.kind == .install
            ? nil : .init(installedApplicationID: installedID, key: slot, revision: try .init(rawValue: 4))
        return try .init(plan: plan, attemptID: attempt, target: slot, previous: previous,
            minimumRevision: minimumRevision, deadline: deadline ?? self.deadline)
    }

    func viewer(_ readback: InstallUpdateResults.Readback, clock: InstallResultClock = .init(nowValue: 10))
        -> InstallUpdateResults {
        .init(clock: clock, readCurrent: { _ in (scope, generations) }, readOwner: { _ in readback })
    }

    func initial(attempt: AttemptID? = nil) throws -> OperationSnapshot {
        try .init(plan: plan, attemptID: attempt ?? self.attempt)
    }

    func running(attempt: AttemptID? = nil) throws -> OperationSnapshot {
        let created = try initial(attempt: attempt)
        let queued = try transition(created, to: .queued, evidence: .planAdmitted(
            .init(requestID: plan.requestID, version: plan.version, disposition: .accepted, at: now))).snapshot
        return try transition(queued, to: .running, evidence: .readiness(
            .init(dependencies: .satisfied, conflictLock: .satisfied, preconditions: .satisfied,
                  currentGenerations: generations, at: now))).snapshot
    }

    func transition(_ snapshot: OperationSnapshot, to state: OperationState, evidence: OperationTransitionEvidence)
        throws -> (snapshot: OperationSnapshot, event: CommittedOperationEvent) {
        try step(snapshot, .transition(to: state, evidence: evidence))
    }

    func acknowledged(attempt: AttemptID? = nil, certainty: EffectCertainty = .confirmed)
        throws -> (snapshot: OperationSnapshot, effect: OperationEffectIntent) {
        let running = try running(attempt: attempt)
        let effect = OperationEffectIntent(operationID: plan.operationID, effectID: .init(UUID()), attemptID: running.attemptID,
            planVersion: plan.version, kind: .deviceInstall, scope: scope, generations: generations,
            subjectIDs: [.installedApplication(slot)], deadline: deadline, requiresObservation: true)
        let intended = try step(running, .effectIntended(effect, at: now)).snapshot
        let submitted = try step(intended, .effectSubmitted(effectID: effect.effectID, attemptID: running.attemptID, at: now)).snapshot
        let receipt = EffectReceipt(operationID: plan.operationID, effectID: effect.effectID,
            scope: scope, generations: generations, subjectIDs: effect.subjectIDs, recordedAt: wall,
            certainty: certainty, evidence: .init(level: .serviceAcknowledged))
        return (try step(submitted, .effectAcknowledged(receipt, attemptID: running.attemptID)).snapshot, effect)
    }

    func recovering(partial: Bool) throws -> OperationSnapshot {
        let dispatched = try acknowledged(certainty: partial ? .partial : .confirmed)
        let unknown = partial ? dispatched.snapshot : try step(dispatched.snapshot,
            .effectMarkedUnknown(effectID: dispatched.effect.effectID, attemptID: attempt)).snapshot
        return try transition(unknown, to: .recoveryRequired,
            evidence: .uncertainOutcome(partial ? .partialEffect : .effectOutcomeUnknown)).snapshot
    }

    func committed(attempt: AttemptID? = nil, installedID: InstalledAppID? = nil, recordRevision: UInt64 = 5,
                   evidence: EvidenceLevel = .independentlyObserved, recordKey: InstalledApplicationKey? = nil,
                   recordSource: SourceID? = nil, originalBundle: OriginalBundleID? = nil)
        throws -> InstallUpdateResults.Readback {
        let confirmedTarget = try acknowledged(attempt: attempt)
        let identity = confirmedTarget.snapshot.attemptID
        let observation = Observation(id: .init(UUID()), operationID: plan.operationID,
            effectID: confirmedTarget.effect.effectID, scope: scope, generations: generations,
            subjectIDs: confirmedTarget.effect.subjectIDs, observedAt: wall, evidence: .init(level: .independentlyObserved))
        let observed = try step(confirmedTarget.snapshot, .effectObserved(observation, attemptID: identity)).snapshot
        let completion = OperationCommitReceipt(operationID: plan.operationID, attemptID: identity, planVersion: plan.version,
            observedEffectIDs: [confirmedTarget.effect.effectID], outcomeDigest: digest, committedAt: wall)
        let terminal = try transition(observed, to: .succeeded, evidence: .committed(completion, at: now))

        let key = recordKey ?? slot
        let recordScope = try Scope(installationID: scope.installationID, deviceID: key.deviceID,
            appID: .installed(key), sourceID: recordSource ?? source)
        let record = try InstalledApplicationRecord(installedApplicationID: installedID ?? self.installedID,
            key: key, revision: .init(rawValue: recordRevision), scope: recordScope,
            mainBundlePath: .init(rawValue: "Payload/Fixture.app"), originalMainBundleID: originalBundle ?? original,
            extensions: [], profileBindings: [], version: "2.0", build: "7", installedAt: wall,
            activity: .active, evidence: .init(level: evidence))
        let installed = try AppInstalledStateSnapshot(operationID: plan.operationID, scope: scope, generations: generations,
            key: key, presence: .present, currentRecord: record, lastKnownGoodRecord: nil, observedAt: wall,
            evidence: .init(level: evidence))
        let revision = try StoreRevision(schemaID: .init(rawValue: UUID()), schemaVersion: 1, scope: scope, generations: generations, value: 1)
        let receipt = try JournalReceipt(command: .commitOutcome(event: terminal.event, installedState: installed),
            owner: .appManagement, revision: revision, outcome: .outcomeCommitted(terminal.event, installedState: installed))
        return .init(snapshot: terminal.snapshot, outcomeReceipt: receipt)
    }

    private func step(_ snapshot: OperationSnapshot, _ payload: OperationEventPayload)
        throws -> (snapshot: OperationSnapshot, event: CommittedOperationEvent) {
        let event = OperationEvent(operationID: snapshot.operationID, attemptID: snapshot.attemptID,
            expectedRevision: snapshot.revision, payload: payload)
        let result = try OperationReducer().reduce(snapshot, event)
        return (result, try CommittedOperationEvent(before: snapshot, event: event, committedSnapshot: result))
    }
}

private actor InstallResultAuthority {
    private(set) var generations: ContextGenerations
    init(generations: ContextGenerations) { self.generations = generations }
    func displace() { generations = .init(device: .init(rawValue: 3), pairing: generations.pairing) }
}

private struct InstallResultClock: MonotonicClock {
    let nowValue: UInt64
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: nowValue) }
}
