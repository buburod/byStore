import Foundation
import XCTest
import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTCFG0018PersistenceTests: XCTestCase {
    func testSET069PersistsExplicitValuesAcrossCloseAndReopenWithoutDeletingFiles() async throws {
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let marker = rootURL.appendingPathComponent("must-remain.txt")
        try Data("local-data".utf8).write(to: marker)

        let installationID = InstallationID(rawValue: Self.uuid(1))
        let scope = try Scope(installationID: installationID)
        let generations = ContextGenerations()
        let schema = try Self.storeSchema(2)
        let firstStore = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let firstRevision = try Self.readyRevision(await firstStore.open(schema))
        let absentProjection = try M17Settings.project(
            state: nil, expectedScope: scope, schema: schema, storeRevision: firstRevision
        )
        XCTAssertFalse(absentProjection.recreateDatabaseOnNextStart)
        XCTAssertFalse(absentProjection.hasExplicitlyStoredValue)

        let falsePlan = try Self.plan(
            value: false,
            previous: nil,
            revision: firstRevision,
            schema: schema,
            operationByte: 3,
            attemptByte: 4
        )
        let falseReceipt = try await firstStore.commit(.ownerChanges(falsePlan), expectedRevision: firstRevision)
        let falseSavedRevision = try XCTUnwrap(falseReceipt.resultingRevision)
        let falseReadValue = try await firstStore.readHistorical(
            owner: .persistenceSecurity,
            key: .m17DatabaseMaintenance(installationID),
            scope: scope,
            generations: generations
        )
        let falseRead = try XCTUnwrap(falseReadValue)
        let falseState = try Self.state(falseRead)
        XCTAssertEqual(falseRead.recordRevision, falseState.ownerRevision.rawValue)
        XCTAssertEqual(falseState.recreateDatabaseOnNextStart, false)
        let falseProjection = try M17Settings.project(
            state: falseState, expectedScope: scope, schema: schema, storeRevision: falseSavedRevision
        )
        XCTAssertFalse(falseProjection.recreateDatabaseOnNextStart)
        XCTAssertTrue(falseProjection.hasExplicitlyStoredValue)
        try await firstStore.close()

        let secondStore = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let secondRevision = try Self.readyRevision(await secondStore.open(schema))
        let reopenedFalseValue = try await secondStore.readHistorical(
            owner: .persistenceSecurity,
            key: .m17DatabaseMaintenance(installationID),
            scope: scope,
            generations: generations
        )
        let reopenedFalse = try XCTUnwrap(reopenedFalseValue)
        let reopenedFalseState = try Self.state(reopenedFalse)
        XCTAssertEqual(reopenedFalse.recordRevision, reopenedFalseState.ownerRevision.rawValue)
        XCTAssertEqual(reopenedFalseState, falseState)
        let reopenedFalseProjection = try M17Settings.project(
            state: reopenedFalseState, expectedScope: scope, schema: schema, storeRevision: secondRevision
        )
        XCTAssertFalse(reopenedFalseProjection.recreateDatabaseOnNextStart)
        XCTAssertTrue(reopenedFalseProjection.hasExplicitlyStoredValue)

        let truePlan = try Self.plan(
            value: true,
            previous: reopenedFalseState,
            revision: secondRevision,
            schema: schema,
            operationByte: 5,
            attemptByte: 6
        )
        let trueReceipt = try await secondStore.commit(.ownerChanges(truePlan), expectedRevision: secondRevision)
        let trueSavedRevision = try XCTUnwrap(trueReceipt.resultingRevision)
        XCTAssertGreaterThan(trueSavedRevision.value, secondRevision.value)
        XCTAssertEqual(reopenedFalseState.recreateDatabaseOnNextStart, false)
        XCTAssertFalse(reopenedFalseProjection.recreateDatabaseOnNextStart)
        XCTAssertTrue(reopenedFalseProjection.hasExplicitlyStoredValue)
        XCTAssertEqual(reopenedFalseProjection.ownerRevision?.rawValue, 1)
        XCTAssertEqual(reopenedFalseProjection.storeRevision, secondRevision)
        try await secondStore.close()

        let finalStore = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let finalRevision = try Self.readyRevision(await finalStore.open(schema))
        let finalReadValue = try await finalStore.readHistorical(
            owner: .persistenceSecurity,
            key: .m17DatabaseMaintenance(installationID),
            scope: scope,
            generations: generations
        )
        let finalRead = try XCTUnwrap(finalReadValue)
        let finalState = try Self.state(finalRead)
        XCTAssertEqual(finalRead.recordRevision, finalState.ownerRevision.rawValue)
        XCTAssertEqual(finalState.ownerRevision.rawValue, 2)
        let finalProjection = try M17Settings.project(
            state: finalState, expectedScope: scope, schema: schema, storeRevision: finalRevision
        )
        XCTAssertEqual(finalRevision, trueSavedRevision)
        XCTAssertEqual(finalProjection.storeRevision, trueSavedRevision)
        XCTAssertTrue(finalProjection.recreateDatabaseOnNextStart)
        XCTAssertTrue(finalProjection.hasExplicitlyStoredValue)
        XCTAssertEqual(try Data(contentsOf: marker), Data("local-data".utf8))
        try await finalStore.close()
    }

    func testSET069UnknownCommitOutcomeReconcilesExactOwnerRequestAfterReopenWithoutExecutingIt() async throws {
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let marker = rootURL.appendingPathComponent("last-good.txt")
        try Data("last-good".utf8).write(to: marker)

        let installationID = InstallationID(rawValue: Self.uuid(10))
        let scope = try Scope(installationID: installationID)
        let generations = ContextGenerations()
        let schema = try Self.storeSchema(11)
        let (base, plan): (StoreRevision, OwnerMutationPlan) = try await {
            let store = Self.makeStore(rootURL: rootURL, installationID: installationID)
            let base = try Self.readyRevision(await store.open(schema))
            let plan = try Self.plan(
                value: true,
                previous: nil,
                revision: base,
                schema: schema,
                operationByte: 12,
                attemptByte: 13
            )

            await store.armFaultForTesting(.unknownAfterSave)
            let unknown = try await store.commit(.ownerChanges(plan), expectedRevision: base)
            guard case .unknown(let failure) = unknown.disposition else {
                throw Failure(classification: FailureClassification(
                    domain: .persistence, code: .integrityFailure, phase: .committing,
                    retry: .never, effectCertainty: .unavailable, recoveryAction: .none
                ))
            }
            XCTAssertEqual(failure.code, .unknownOutcome)
            XCTAssertNil(unknown.resultingRevision)
            XCTAssertEqual(unknown.batchID, plan.id)
            XCTAssertEqual(unknown.expectedRevision, base)
            XCTAssertEqual(plan.operation.operationID.rawValue, Self.uuid(12))
            XCTAssertEqual(plan.operation.attemptID.rawValue, plan.id)
            try await store.close()
            return (base, plan)
        }()

        let reopenedStore = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let reopenedRevision = try Self.readyRevision(await reopenedStore.open(schema))
        XCTAssertEqual(reopenedRevision, try base.successor())

        let reconciled = try await reopenedStore.commit(.ownerChanges(plan), expectedRevision: base)
        XCTAssertEqual(reconciled.disposition, .committed)
        XCTAssertEqual(reconciled.resultingRevision, reopenedRevision)

        let repeatedReplay = try await reopenedStore.commit(.ownerChanges(plan), expectedRevision: base)
        XCTAssertEqual(repeatedReplay.disposition, .committed)
        XCTAssertEqual(repeatedReplay.resultingRevision, reopenedRevision)
        let replayedRevision = try await reopenedStore.revision(for: scope, generations: generations)
        XCTAssertEqual(replayedRevision, reopenedRevision)

        let changedPayload = try Self.plan(
            value: false,
            previous: nil,
            revision: base,
            schema: schema,
            operationByte: 12,
            attemptByte: 13
        )
        do {
            _ = try await reopenedStore.commit(.ownerChanges(changedPayload), expectedRevision: base)
            XCTFail("Reusing the persisted mutation identity with another payload must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let readValue = try await reopenedStore.readHistorical(
            owner: .persistenceSecurity,
            key: .m17DatabaseMaintenance(installationID),
            scope: scope,
            generations: generations
        )
        let read = try XCTUnwrap(readValue)
        let state = try Self.state(read)
        XCTAssertEqual(read.recordRevision, state.ownerRevision.rawValue)
        XCTAssertEqual(state.ownerRevision.rawValue, 1)
        XCTAssertTrue(state.recreateDatabaseOnNextStart == true)
        XCTAssertEqual(try Data(contentsOf: marker), Data("last-good".utf8))
        try await reopenedStore.close()
    }

    func testSET069CancellationDeadlineAndPartialFailurePreserveLastGoodState() async throws {
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let marker = rootURL.appendingPathComponent("last-good.txt")
        try Data("last-good".utf8).write(to: marker)

        let installationID = InstallationID(rawValue: Self.uuid(21))
        let scope = try Scope(installationID: installationID)
        let generations = ContextGenerations()
        let schema = try Self.storeSchema(22)
        let store = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let base = try Self.readyRevision(await store.open(schema))

        let initialPlan = try Self.plan(
            value: false,
            previous: nil,
            revision: base,
            schema: schema,
            operationByte: 23,
            attemptByte: 24
        )
        let initialReceipt = try await store.commit(.ownerChanges(initialPlan), expectedRevision: base)
        let lastGoodRevision = try XCTUnwrap(initialReceipt.resultingRevision)
        let initialRead = try await store.readHistorical(
            owner: .persistenceSecurity,
            key: .m17DatabaseMaintenance(installationID),
            scope: scope,
            generations: generations
        )
        let lastGoodState = try Self.state(XCTUnwrap(initialRead))

        let cancelledPlan = try Self.plan(
            value: true,
            previous: lastGoodState,
            revision: lastGoodRevision,
            schema: schema,
            operationByte: 25,
            attemptByte: 26
        )
        let cancellationTask = Task<FailureCode?, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await store.commit(.ownerChanges(cancelledPlan), expectedRevision: lastGoodRevision)
                return nil
            } catch let failure as Failure {
                return failure.code
            } catch {
                return nil
            }
        }
        let cancellationCode = await cancellationTask.value
        XCTAssertEqual(cancellationCode, .cancelled)

        let expiredPlan = try Self.plan(
            value: true,
            previous: lastGoodState,
            revision: lastGoodRevision,
            schema: schema,
            operationByte: 27,
            attemptByte: 28,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1))
        )
        do {
            _ = try await store.commit(.ownerChanges(expiredPlan), expectedRevision: lastGoodRevision)
            XCTFail("Expired request must be rejected before persistence.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }

        let partialPlan = try Self.plan(
            value: true,
            previous: lastGoodState,
            revision: lastGoodRevision,
            schema: schema,
            operationByte: 29,
            attemptByte: 30
        )
        await store.armFaultForTesting(.failAfterFirstMutation)
        do {
            _ = try await store.commit(.ownerChanges(partialPlan), expectedRevision: lastGoodRevision)
            XCTFail("Injected transaction failure must preserve the prior state.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }

        let persistedRevision = try await store.revision(for: scope, generations: generations)
        XCTAssertEqual(persistedRevision, lastGoodRevision)
        let persisted = try await store.readHistorical(
            owner: .persistenceSecurity,
            key: .m17DatabaseMaintenance(installationID),
            scope: scope,
            generations: generations
        )
        let persistedState = try Self.state(XCTUnwrap(persisted))
        XCTAssertEqual(persistedState, lastGoodState)
        XCTAssertFalse(try M17Settings.project(
            state: persistedState,
            expectedScope: scope,
            schema: schema,
            storeRevision: persistedRevision
        ).recreateDatabaseOnNextStart)
        XCTAssertEqual(try Data(contentsOf: marker), Data("last-good".utf8))
        try await store.close()
    }

    func testSET069PersistedCASRejectsStaleAndFabricatedOwnerRevisions() async throws {
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let marker = rootURL.appendingPathComponent("last-good.txt")
        try Data("last-good".utf8).write(to: marker)

        let installationID = InstallationID(rawValue: Self.uuid(41))
        let scope = try Scope(installationID: installationID)
        let generations = ContextGenerations()
        let schema = try Self.storeSchema(42)
        let store = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let base = try Self.readyRevision(await store.open(schema))
        let first = try Self.plan(value: false, previous: nil, revision: base, schema: schema,
                                  operationByte: 43, attemptByte: 44)
        let firstReceipt = try await store.commit(.ownerChanges(first), expectedRevision: base)
        let firstRevision = try XCTUnwrap(firstReceipt.resultingRevision)
        let firstReadValue = try await store.readHistorical(
            owner: .persistenceSecurity, key: .m17DatabaseMaintenance(installationID),
            scope: scope, generations: generations
        )
        let firstRead = try XCTUnwrap(firstReadValue)
        let firstState = try Self.state(firstRead)
        let second = try Self.plan(value: true, previous: firstState, revision: firstRevision, schema: schema,
                                   operationByte: 45, attemptByte: 46)
        let secondReceipt = try await store.commit(.ownerChanges(second), expectedRevision: firstRevision)
        let currentRevision = try XCTUnwrap(secondReceipt.resultingRevision)
        let currentReadValue = try await store.readHistorical(
            owner: .persistenceSecurity, key: .m17DatabaseMaintenance(installationID),
            scope: scope, generations: generations
        )
        let currentRead = try XCTUnwrap(currentReadValue)
        let currentState = try Self.state(currentRead)
        XCTAssertEqual(currentState.ownerRevision.rawValue, 2)

        let stalePrevious = try Self.plan(value: false, previous: firstState, revision: currentRevision,
                                          schema: schema, operationByte: 47, attemptByte: 48)
        try await Self.assertRejected(
            stalePrevious, expectedRevision: currentRevision, store: store, expectedCode: .integrityFailure
        )

        let omittedPrevious = try Self.plan(value: false, previous: nil, revision: currentRevision,
                                            schema: schema, operationByte: 49, attemptByte: 50)
        try await Self.assertRejected(
            omittedPrevious, expectedRevision: currentRevision, store: store, expectedCode: .integrityFailure
        )

        for (index, fabricatedOwnerRevision) in [UInt64(1), 2, 4].enumerated() {
            let plan = try Self.rawRevisionPlan(
                value: false,
                ownerRevision: fabricatedOwnerRevision,
                revision: currentRevision,
                schema: schema,
                operationByte: UInt8(51 + index * 2),
                attemptByte: UInt8(52 + index * 2)
            )
            try await Self.assertRejected(
                plan, expectedRevision: currentRevision, store: store, expectedCode: .integrityFailure
            )
        }

        try await Self.assertRejected(
            try Self.plan(value: false, previous: currentState, revision: firstRevision, schema: schema,
                          operationByte: 57, attemptByte: 58),
            expectedRevision: firstRevision, store: store, expectedCode: .staleGeneration
        )

        let afterRejections = try await store.revision(for: scope, generations: generations)
        XCTAssertEqual(afterRejections, currentRevision)
        let finalReadValue = try await store.readHistorical(
            owner: .persistenceSecurity, key: .m17DatabaseMaintenance(installationID),
            scope: scope, generations: generations
        )
        let finalRead = try XCTUnwrap(finalReadValue)
        XCTAssertEqual(try Self.state(finalRead), currentState)
        XCTAssertEqual(try Data(contentsOf: marker), Data("last-good".utf8))
        try await store.close()
    }

    func testSET069PersistedCASRejectsPreviousStateWhenOwnerRecordIsAbsent() async throws {
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let installationID = InstallationID(rawValue: Self.uuid(38))
        let scope = try Scope(installationID: installationID)
        let generations = ContextGenerations()
        let schema = try Self.storeSchema(39)
        let store = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let base = try Self.readyRevision(await store.open(schema))
        let nonexistentPrevious = try M17DatabaseMaintenanceState(
            scope: scope,
            ownerRevision: M17OwnerStateRevision(rawValue: 1),
            recreateDatabaseOnNextStart: false
        )
        let invalidInitialPlan = try Self.plan(
            value: true,
            previous: nonexistentPrevious,
            revision: base,
            schema: schema,
            operationByte: 40,
            attemptByte: 41
        )

        try await Self.assertRejected(
            invalidInitialPlan,
            expectedRevision: base,
            store: store,
            expectedCode: .integrityFailure
        )

        let unchangedRevision = try await store.revision(for: scope, generations: generations)
        XCTAssertEqual(unchangedRevision, base)
        let absentRead = try await store.readHistorical(
            owner: .persistenceSecurity,
            key: .m17DatabaseMaintenance(installationID),
            scope: scope,
            generations: generations
        )
        XCTAssertNil(absentRead)
        try await store.close()
    }

    func testSET069PrivateStoreRejectsCrossInstallationMutationScope() async throws {
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let storeInstallation = InstallationID(rawValue: Self.uuid(61))
        let otherInstallation = InstallationID(rawValue: Self.uuid(62))
        let otherScope = try Scope(installationID: otherInstallation)
        let schema = try Self.storeSchema(63)
        let store = Self.makeStore(rootURL: rootURL, installationID: storeInstallation)
        _ = try Self.readyRevision(await store.open(schema))
        let foreignRevision = try Self.storeRevision(schema: schema, scope: otherScope, value: 0)
        let plan = try Self.plan(value: true, previous: nil, revision: foreignRevision, schema: schema,
                                 operationByte: 64, attemptByte: 65)

        try await Self.assertRejected(
            plan, expectedRevision: foreignRevision, store: store, expectedCode: .staleGeneration
        )
        let ownScope = try Scope(installationID: storeInstallation)
        let unchangedRevision = try await store.revision(for: ownScope, generations: ContextGenerations())
        XCTAssertEqual(unchangedRevision.value, 0)
        try await store.close()
    }

    func testSET069OwnerRevisionRemainsStableAfterUnrelatedPersistedCommit() async throws {
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let installationID = InstallationID(rawValue: Self.uuid(66))
        let scope = try Scope(installationID: installationID)
        let generations = ContextGenerations()
        let schema = try Self.storeSchema(67)
        let store = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let base = try Self.readyRevision(await store.open(schema))
        let settingPlan = try Self.plan(value: false, previous: nil, revision: base, schema: schema,
                                        operationByte: 68, attemptByte: 69)
        let settingReceipt = try await store.commit(.ownerChanges(settingPlan), expectedRevision: base)
        let settingRevision = try XCTUnwrap(settingReceipt.resultingRevision)
        let initialValue = try await store.readHistorical(
            owner: .persistenceSecurity, key: .m17DatabaseMaintenance(installationID),
            scope: scope, generations: generations
        )
        let initialState = try Self.state(XCTUnwrap(initialValue))

        let unrelatedPlan = try Self.operationPlan(scope: scope, operationByte: 70, attemptByte: 71)
        let unrelatedReceipt = try await store.commit(.ownerChanges(unrelatedPlan), expectedRevision: settingRevision)
        let unrelatedRevision = try XCTUnwrap(unrelatedReceipt.resultingRevision)
        let currentValue = try await store.readHistorical(
            owner: .persistenceSecurity, key: .m17DatabaseMaintenance(installationID),
            scope: scope, generations: generations
        )
        let currentState = try Self.state(XCTUnwrap(currentValue))
        XCTAssertEqual(currentValue?.recordRevision, 1)
        XCTAssertEqual(currentState, initialState)

        let projection = try M17Settings.project(
            state: currentState, expectedScope: scope, schema: schema, storeRevision: unrelatedRevision
        )
        XCTAssertEqual(projection.ownerRevision?.rawValue, 1)
        XCTAssertEqual(projection.storeRevision, unrelatedRevision)
        XCTAssertFalse(projection.recreateDatabaseOnNextStart)
        XCTAssertTrue(projection.hasExplicitlyStoredValue)
        try await store.close()
    }

    private static func state(_ read: PrivateOwnerRecordRead) throws -> M17DatabaseMaintenanceState {
        guard case .m17DatabaseMaintenance(let state) = try read.valueForCurrentWork() else {
            throw Failure(
                classification: FailureClassification(
                    domain: .persistence,
                    code: .integrityFailure,
                    phase: .observing,
                    retry: .never,
                    effectCertainty: .unavailable,
                    recoveryAction: .repairConfiguration
                )
            )
        }
        return state
    }

    private static func plan(
        value: Bool,
        previous: M17DatabaseMaintenanceState?,
        revision: StoreRevision,
        schema: StoreSchema,
        operationByte: UInt8,
        attemptByte: UInt8,
        deadline: MonotonicDeadline? = nil
    ) throws -> OwnerMutationPlan {
        let attempt = uuid(attemptByte)
        let operation = OperationIdentity(
            operationID: OperationID(rawValue: uuid(operationByte)),
            attemptID: AttemptID(rawValue: attempt)
        )
        return try M17Settings.makeMutationPlan(
            recreateDatabaseOnNextStart: value,
            replacing: previous,
            expectedRevision: revision,
            schema: schema,
            operation: operation,
            planID: attempt,
            deadline: try deadline ?? MonotonicDeadline.after(nanoseconds: 60_000_000_000, using: IntegrationClock())
        )
    }

    private static func rawRevisionPlan(
        value: Bool,
        ownerRevision: UInt64,
        revision: StoreRevision,
        schema: StoreSchema,
        operationByte: UInt8,
        attemptByte: UInt8
    ) throws -> OwnerMutationPlan {
        let scope = revision.scope
        let attempt = uuid(attemptByte)
        let operation = OperationIdentity(
            operationID: OperationID(rawValue: uuid(operationByte)),
            attemptID: AttemptID(rawValue: attempt)
        )
        let state = try M17DatabaseMaintenanceState(
            scope: scope,
            ownerRevision: M17OwnerStateRevision(rawValue: ownerRevision),
            recreateDatabaseOnNextStart: value
        )
        return try OwnerMutationPlan(
            id: attempt,
            owner: .persistenceSecurity,
            operation: operation,
            scope: scope,
            generations: ContextGenerations(),
            deadline: try MonotonicDeadline.after(nanoseconds: 60_000_000_000, using: IntegrationClock()),
            mutations: [.upsert(.m17DatabaseMaintenance(state))]
        )
    }

    private static func operationPlan(
        scope: Scope,
        operationByte: UInt8,
        attemptByte: UInt8
    ) throws -> OwnerMutationPlan {
        let operationID = OperationID(rawValue: uuid(operationByte))
        let attemptID = AttemptID(rawValue: uuid(attemptByte))
        let requestID = RequestID(rawValue: uuid(UInt8(operationByte &+ 1)))
        let identity = OperationIdentity(
            operationID: operationID, attemptID: attemptID, requestID: requestID
        )
        let context = try FrozenContext(
            operationID: operationID,
            scope: scope,
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: ContextGenerations(),
            deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 1_900_000_000)),
            interactionPolicy: .foreground
        )
        let plan = try OperationPlan(
            kind: .selfUpdate,
            context: context,
            requestID: requestID,
            version: OperationPlanVersion(
                revision: 1,
                digest: SHA256Digest(bytes: Data(repeating: 0x7A, count: 32))
            ),
            deadline: try MonotonicDeadline.after(nanoseconds: 60_000_000_000, using: IntegrationClock())
        )
        let snapshot = try OperationSnapshot(plan: plan, attemptID: attemptID)
        return try OwnerMutationPlan(
            id: attemptID.rawValue,
            owner: .operations,
            operation: identity,
            scope: scope,
            generations: ContextGenerations(),
            deadline: try MonotonicDeadline.after(nanoseconds: 60_000_000_000, using: IntegrationClock()),
            mutations: [.upsert(.operation(snapshot))]
        )
    }

    private static func assertRejected(
        _ plan: OwnerMutationPlan,
        expectedRevision: StoreRevision,
        store: PrivateStore,
        expectedCode: FailureCode,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        do {
            _ = try await store.commit(.ownerChanges(plan), expectedRevision: expectedRevision)
            XCTFail("The invalid M17 mutation must be rejected.", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expectedCode, file: file, line: line)
        }
    }

    private static func readyRevision(_ readiness: StoreReadiness) throws -> StoreRevision {
        guard case .ready(let revision) = readiness else {
            throw Failure(
                classification: FailureClassification(
                    domain: .persistence,
                    code: .unavailable,
                    phase: .acquiring,
                    retry: .newAttempt,
                    effectCertainty: .unavailable,
                    recoveryAction: .repairConfiguration
                )
            )
        }
        return revision
    }

    private static func makeStore(rootURL: URL, installationID: InstallationID) -> PrivateStore {
        PrivateStore(rootURL: rootURL, installationID: installationID, writerAuthorized: true)
    }

    private static func storeSchema(_ ordinal: UInt8) throws -> StoreSchema {
        try StoreSchema(
            id: StoreSchemaID(rawValue: uuid(ordinal)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
    }

    private static func storeRevision(schema: StoreSchema, scope: Scope, value: UInt64) throws -> StoreRevision {
        try StoreRevision(
            schemaID: schema.id,
            schemaVersion: schema.version,
            scope: scope,
            generations: ContextGenerations(),
            value: value
        )
    }

    private static func installationScope(_ ordinal: UInt8) throws -> Scope {
        try Scope(installationID: InstallationID(rawValue: uuid(ordinal)))
    }

    private static func integrationRoot() throws -> URL {
        let base = ProcessInfo.processInfo.environment["BYSTORE_TASK_TMP_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let root = base.appendingPathComponent("BSTCFG0018Persistence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }
}

private struct IntegrationClock: MonotonicClock {
    func now() -> MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }
}
