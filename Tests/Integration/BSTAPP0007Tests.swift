import ByStoreDomain
import Foundation
import XCTest
@testable import ByStore
#if os(iOS)
@testable import ByStoreInfrastructure
#endif

final class BSTAPP0007Tests: XCTestCase {
    func testFreshLaunchInitializesOneInstallationMarkerAndReobservesOnRestart() async throws {
        let fixture = try LaunchFixture()
        let vault = TestLaunchVault(.empty)
        let first = try await fixture.lifecycle(vault).bootstrap(LaunchInput(sceneReason: .processStart))
        XCTAssertTrue(first.firstLaunchIdentity.isFirstLaunch)
        XCTAssertEqual(first.firstLaunchIdentity.vault.presence, .empty)
        XCTAssertEqual(first.firstLaunchIdentity.vault.request.scope, fixture.scope.identity)
        XCTAssertEqual(first.firstLaunchIdentity.vault.request.configurationSnapshotID.revision.rawValue, 0)
        XCTAssertEqual(first.launchState.firstLaunch, fixture.date)
        XCTAssertFalse(first.launchState.hasCompletedOnboarding)
        XCTAssertEqual(first.recovery, .pending)
        XCTAssertEqual(first.restoration, .none)

        let restarted = try await fixture.lifecycle(vault, date: fixture.date.addingTimeInterval(10)).resume()
        XCTAssertFalse(restarted.firstLaunchIdentity.isFirstLaunch)
        XCTAssertEqual(restarted.launchState.firstLaunch, first.launchState.firstLaunch)
        XCTAssertEqual(restarted.configurationSnapshotID, first.configurationSnapshotID)
        XCTAssertEqual(restarted.firstLaunchIdentity.vault.request.configurationSnapshotID, first.configurationSnapshotID)
        XCTAssertNotEqual(restarted.firstLaunchIdentity.vault.request.operationID, first.firstLaunchIdentity.vault.request.operationID)
        let counts = await fixture.configuration.counts
        XCTAssertEqual(counts.saves, 1)
    }

    func testMissingLocalMarkerWithSurvivingVaultDoesNotRestoreAnIdentity() async throws {
        let fixture = try LaunchFixture(installationID: InstallationID(launchUUID(2)))
        let vault = TestLaunchVault(.itemsPresent)
        let boot = try await fixture.lifecycle(vault).bootstrap(LaunchInput(
            sceneReason: .externalAction, pendingAction: PendingActionReference(id: launchUUID(3))
        ))
        XCTAssertTrue(boot.firstLaunchIdentity.isFirstLaunch)
        XCTAssertEqual(boot.firstLaunchIdentity.vault.presence, .itemsPresent)
        XCTAssertEqual(boot.firstLaunchIdentity.vault.request.scope, fixture.scope.identity)
        XCTAssertEqual(boot.onboardingSteps, OnboardingStep.allCases)
        XCTAssertNil(boot.launchState.lastGoodScope)
        XCTAssertEqual(boot.restoration, .none)
        XCTAssertEqual(boot.recovery, .pending)
        XCTAssertFalse(String(reflecting: boot.firstLaunchIdentity).contains(fixture.scope.identity.installationID.rawValue.uuidString))
        XCTAssertFalse(String(reflecting: boot.firstLaunchIdentity.vault).contains(fixture.scope.identity.installationID.rawValue.uuidString))
    }

    func testLockedOrUnavailableVaultPreservesBothMissingAndExistingLaunchState() async throws {
        for existing in [false, true] {
            let fixture = try LaunchFixture(existing: existing)
            let vault = TestLaunchVault(.itemsPresent)
            await vault.setFailure(.unavailable)
            let before = try await fixture.configuration.snapshot(fixture.scope)
            let shell = try fixture.lifecycle(vault)
            do {
                _ = try await shell.bootstrap(LaunchInput(sceneReason: .processStart))
                XCTFail("An unavailable vault must stop initialization")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .unavailable)
                XCTAssertFalse(String(reflecting: failure).contains(fixture.scope.identity.installationID.rawValue.uuidString))
            }
            let after = try await fixture.configuration.snapshot(fixture.scope)
            XCTAssertEqual(after, before)
            let blockedRecovery = await fixture.recovery.calls
            XCTAssertEqual(blockedRecovery, 0)

            await vault.setFailure(nil)
            let boot = try await shell.resume()
            XCTAssertEqual(boot.firstLaunchIdentity.isFirstLaunch, !existing)
            XCTAssertEqual(boot.launchState.hasCompletedOnboarding, existing)
            XCTAssertEqual(boot.firstLaunchIdentity.vault.presence, .itemsPresent)
        }
    }

    func testLaunchVaultRejectsNarrowScopeInvalidSchemaAndInvalidTime() throws {
        let fixture = try LaunchFixture()
        let account = try Scope(installationID: fixture.scope.identity.installationID, accountID: AccountID(launchUUID(4)))
        let instant = fixture.clock.now()
        let future = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: instant.uptimeNanoseconds + 2))
        for (scope, schema) in [(account, UInt32(1)), (fixture.scope.identity, UInt32(0))] {
            XCTAssertThrowsError(try LaunchVaultRequest(
                operationID: OperationID(launchUUID(5)),
                configurationSnapshotID: ConfigSnapshotID(scope: scope, schemaVersion: schema,
                                                           revision: ConfigurationRevision(rawValue: 0)),
                requestedAt: instant, deadline: future
            )) { error in
                XCTAssertEqual((error as? Failure)?.code, .invalidInput)
            }
        }
        XCTAssertThrowsError(try LaunchVaultRequest(
            operationID: OperationID(launchUUID(5)),
            configurationSnapshotID: ConfigSnapshotID(scope: fixture.scope.identity, schemaVersion: 1,
                                                       revision: ConfigurationRevision(rawValue: 0)),
            requestedAt: instant, deadline: MonotonicDeadline(instant: instant)
        )) { error in
            XCTAssertEqual((error as? Failure)?.code, .deadlineExceeded)
        }
    }

    func testForeignInstallationPriorRequestAndFutureObservationCannotInitialize() async throws {
        for variant in InvalidLaunchVault.Variant.allCases {
            let fixture = try LaunchFixture()
            let shell = try fixture.lifecycle(InvalidLaunchVault(variant: variant))
            do {
                _ = try await shell.resume()
                XCTFail("Unbound observations must be rejected")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .staleGeneration)
            }
            let persisted = try await fixture.configuration.snapshot(fixture.scope)
            XCTAssertNil(persisted.applicationLaunchState)
            let blockedRecovery = await fixture.recovery.calls
            XCTAssertEqual(blockedRecovery, 0)
        }
    }

    func testCancellationAndExpiryDuringVaultReadDoNotSetMarker() async throws {
        for cancelled in [false, true] {
            let fixture = try LaunchFixture()
            let vault = HeldLaunchVault()
            let shell = try fixture.lifecycle(vault)
            let boot = Task { try await shell.bootstrap(LaunchInput(sceneReason: .processStart)) }
            let request = await vault.waitForRead()
            if cancelled { boot.cancel() } else { fixture.clock.set(request.deadline.instant) }
            await vault.release()
            do {
                _ = try await boot.value
                XCTFail("A cancelled or expired observation must stop bootstrap")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, cancelled ? .cancelled : .deadlineExceeded)
            }
            let persisted = try await fixture.configuration.snapshot(fixture.scope)
            let blockedRecovery = await fixture.recovery.calls
            XCTAssertNil(persisted.applicationLaunchState)
            XCTAssertEqual(blockedRecovery, 0)
        }
    }

    func testNewSceneSupersedesFirstBootstrapDuringVaultRead() async throws {
        let fixture = try LaunchFixture()
        let vault = HeldLaunchVault()
        let shell = try fixture.lifecycle(vault)
        let retired = Task { try await shell.bootstrap(LaunchInput(sceneReason: .processStart)) }
        _ = await vault.waitForRead()
        let admitted = try await shell.resume()
        await vault.release()
        do {
            _ = try await retired.value
            XCTFail("The retired scene must not publish")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let counts = await fixture.configuration.counts
        let recoveryCalls = await fixture.recovery.calls
        XCTAssertEqual(admitted.configurationSnapshotID.revision.rawValue, 1)
        XCTAssertEqual(counts.saves, 1)
        XCTAssertEqual(recoveryCalls, 1)
    }

    func testUnknownInitializationOutcomeReconcilesFromPersistedStateOnRestart() async throws {
        for committed in [false, true] {
            let fixture = try LaunchFixture()
            let vault = TestLaunchVault(.itemsPresent)
            await fixture.configuration.setFault(committed ? .unknownAfterSave : .unknownBeforeSave)
            do {
                _ = try await fixture.lifecycle(vault).resume()
                XCTFail("Unknown writes must not publish a completed bootstrap")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .unknownOutcome)
                XCTAssertEqual(failure.recoveryAction, .reconcileEffect)
            }
            let recoveryBeforeRestart = await fixture.recovery.calls
            XCTAssertEqual(recoveryBeforeRestart, 0)
            let restartDate = fixture.date.addingTimeInterval(10)
            let boot = try await fixture.lifecycle(vault, date: restartDate).resume()
            XCTAssertEqual(boot.firstLaunchIdentity.isFirstLaunch, !committed)
            XCTAssertEqual(boot.launchState.firstLaunch, committed ? fixture.date : restartDate)
            XCTAssertEqual(boot.configurationSnapshotID.revision.rawValue, 1)
            let counts = await fixture.configuration.counts
            XCTAssertEqual(counts.attempts, committed ? 1 : 2)
            XCTAssertEqual(counts.saves, 1)
        }
    }

    func testFailedSaveAndMalformedCommitReceiptNeverStartRecovery() async throws {
        for invalidReceipt in [false, true] {
            let fixture = try LaunchFixture()
            await fixture.configuration.setFault(invalidReceipt ? .unchangedRevision : .saveFailure)
            do {
                _ = try await fixture.lifecycle(TestLaunchVault(.empty)).resume()
                XCTFail("Bootstrap may not publish without a committed successor")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, invalidReceipt ? .integrityFailure : .persistenceFailure)
            }
            let persisted = try await fixture.configuration.snapshot(fixture.scope)
            let recoveryCalls = await fixture.recovery.calls
            XCTAssertNil(persisted.applicationLaunchState)
            XCTAssertEqual(recoveryCalls, 0)
        }
    }

    #if os(iOS)
    func testSimulatorVaultSurvivesFreshContainerAndP01Reopen() async throws {
        let clock = LaunchTestClock()
        let oldInstallation = InstallationID(launchUUID(5))
        let newInstallation = InstallationID(launchUUID(6))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BSTAPP0007-" + UUID().uuidString)
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: launchUUID(7)),
                                     version: PrivateStore.configurationWriterSchemaVersion, minimumReadableVersion: 1)
        let service = "com.bystore.tests.app0007." + UUID().uuidString.lowercased()
        let vault = try ScopedVault(realKeychainServiceIdentifier: service, clock: clock)
        let oldRoot = root.appendingPathComponent("original")
        let newRoot = root.appendingPathComponent("replacement")
        let (oldStore, oldRepository, oldShell) = try makeSystemLifecycle(oldInstallation, at: oldRoot, schema: schema, vault: vault, clock: clock)
        let fresh = try await oldShell.resume()
        XCTAssertTrue(fresh.firstLaunchIdentity.isFirstLaunch)
        XCTAssertEqual(fresh.firstLaunchIdentity.vault.presence, .empty)
        let productionVault = try ScopedVault(clock: clock)
        let admitted = fresh.firstLaunchIdentity.vault.request
        let admittedObservation = try await productionVault.observeLaunchVault(admitted)
        XCTAssertEqual(admittedObservation.request, admitted)
        let unbound = try LaunchVaultRequest(
            operationID: OperationID(launchUUID(11)),
            configurationSnapshotID: ConfigSnapshotID(
                scope: Scope(installationID: newInstallation), schemaVersion: 1, revision: ConfigurationRevision(rawValue: 0)
            ),
            requestedAt: admitted.requestedAt,
            deadline: admitted.deadline
        )
        do {
            _ = try await productionVault.observeLaunchVault(unbound)
            XCTFail("Production Vault must require an admitted installation")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }

        let oldScope = try Scope(installationID: oldInstallation, accountID: AccountID(launchUUID(8)))
        let operation = OperationIdentity(operationID: OperationID(launchUUID(9)), attemptID: AttemptID(launchUUID(10)))
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 1))
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 20_000))
        let input = SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .accounts, purpose: .accountCredential,
                                operation: operation, scope: oldScope, generations: generations, deadline: deadline)
        let credential = Data("synthetic-original-installation-credential".utf8)
        let seeded = try ScopedVault(realKeychainServiceIdentifier: service, clock: clock,
                                    inputAccess: LaunchTestCredential(input: input, bytes: credential))
        let auth = try VaultScope(owner: .accounts, operation: operation, scope: oldScope, generations: generations,
                                  allowedActions: [.store, .borrow, .release], allowedPurposes: [.accountCredential], deadline: deadline)
        let stored = try await seeded.vault(.store(input, protectionClass: .accountCredential), authorization: auth)
        guard case .stored(let reference) = stored.outcome else { return XCTFail("Expected a synthetic protected item") }
        let completed = try await oldShell.completeOnboarding(expectedSnapshotID: fresh.configurationSnapshotID)
        let oldState = try await oldRepository.snapshot(SettingScope(installationID: oldInstallation))
        XCTAssertEqual(oldState.id, completed.configurationSnapshotID)
        try await oldStore.close()

        let reopenedVault = try ScopedVault(realKeychainServiceIdentifier: service, clock: clock)
        let (newStore, _, replacement) = try makeSystemLifecycle(newInstallation, at: newRoot, schema: schema, vault: reopenedVault, clock: clock)
        let boot = try await replacement.resume()
        XCTAssertTrue(boot.firstLaunchIdentity.isFirstLaunch)
        XCTAssertEqual(boot.firstLaunchIdentity.vault.presence, .itemsPresent)
        XCTAssertEqual(boot.configurationSnapshotID.scope.installationID, newInstallation)
        XCTAssertFalse(boot.launchState.hasCompletedOnboarding)
        XCTAssertNil(boot.launchState.lastGoodScope)
        try await newStore.close()

        let (reopened, _, restarted) = try makeSystemLifecycle(newInstallation, at: newRoot, schema: schema, vault: reopenedVault, clock: clock)
        let resumed = try await restarted.resume()
        XCTAssertFalse(resumed.firstLaunchIdentity.isFirstLaunch)
        XCTAssertEqual(resumed.configurationSnapshotID, boot.configurationSnapshotID)
        XCTAssertEqual(resumed.launchState, boot.launchState)
        XCTAssertEqual(resumed.firstLaunchIdentity.vault.presence, .itemsPresent)
        try await reopened.close()

        let (original, originalRepository, _) = try makeSystemLifecycle(oldInstallation, at: oldRoot, schema: schema, vault: reopenedVault, clock: clock)
        let preserved = try await originalRepository.snapshot(SettingScope(installationID: oldInstallation))
        XCTAssertEqual(preserved, oldState)
        let borrowed = try await reopenedVault.vault(.borrow(reference, operation: operation, leaseDeadline: deadline), authorization: auth)
        guard case .borrowed(let lease) = borrowed.outcome else { return XCTFail("Original owner must retain the synthetic credential") }
        try await reopenedVault.withBorrowedSecret(lease, authorization: auth) { bytes in
            XCTAssertTrue(bytes.elementsEqual(credential))
        }
        _ = try await reopenedVault.vault(.release(lease), authorization: auth)
        try await original.close()
    }

    private func makeSystemLifecycle(_ installationID: InstallationID, at root: URL, schema: StoreSchema,
                                     vault: ScopedVault, clock: LaunchTestClock)
        throws -> (PrivateStore, ConfigurationRepository, AppShellLifecycle) {
        let scope = try Scope(installationID: installationID)
        let store = PrivateStore(rootURL: root, installationID: installationID, clock: clock)
        let generations = ContextGenerations()
        let repository = try ConfigurationRepository(
            store: store, schema: schema, settingSchema: SettingSchema(),
            currentGenerations: generations, clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope: generations], clock: clock)
        )
        return (store, repository, try AppShellLifecycle(
            installationID: installationID, configuration: repository, launchStatePersistence: repository,
            launchVault: vault, recoveryCoordinator: TestLaunchRecovery(installationID: installationID), clock: clock
        ))
    }
    #endif
}

private struct LaunchFixture {
    let scope: SettingScope
    let configuration: TestLaunchConfiguration
    let clock = LaunchTestClock()
    let recovery: TestLaunchRecovery
    let date = Date(timeIntervalSince1970: 1_800_000_000)

    init(installationID: InstallationID = InstallationID(launchUUID(1)), existing: Bool = false) throws {
        scope = try SettingScope(installationID: installationID)
        let state = existing ? try M01LaunchState(firstLaunch: date, hasCompletedOnboarding: true) : nil
        configuration = try TestLaunchConfiguration(scope: scope, state: state)
        recovery = TestLaunchRecovery(installationID: installationID)
    }

    func lifecycle(_ vault: any LaunchVaultObservationPort, date: Date? = nil) throws -> AppShellLifecycle {
        let launchDate = date ?? self.date
        return try AppShellLifecycle(
            installationID: scope.identity.installationID, configuration: configuration,
            launchStatePersistence: configuration, launchVault: vault, recoveryCoordinator: recovery,
            clock: clock, now: { launchDate }
        )
    }
}

private actor TestLaunchConfiguration: ConfigurationPort, M01LaunchStatePersistencePort {
    enum Fault: Equatable { case unknownBeforeSave, unknownAfterSave, saveFailure, unchangedRevision }
    private var current: ConfigSnapshot
    private var fault: Fault?
    private var attempts = 0
    private var saves = 0
    var counts: (attempts: Int, saves: Int) { (attempts, saves) }

    init(scope: SettingScope, state: M01LaunchState?) throws {
        current = try ConfigSnapshot(
            id: ConfigSnapshotID(scope: scope.identity, schemaVersion: 1,
                                 revision: ConfigurationRevision(rawValue: state == nil ? 0 : 1)),
            scope: scope, settings: [], applicationLaunchState: state
        )
    }

    func setFault(_ next: Fault) { fault = next }
    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard scope == current.scope else { throw launchTestFailure(.staleGeneration) }
        return current
    }

    func persistApplicationLaunchState(_ state: M01LaunchState, installationScope: SettingScope,
                                       expectedSnapshotID: ConfigSnapshotID, context: FrozenContext) throws -> ConfigSnapshot {
        guard installationScope == current.scope, current.id == expectedSnapshotID,
              context.scope == installationScope.identity, context.configurationRevision == current.revision else {
            throw launchTestFailure(.staleGeneration)
        }
        attempts += 1
        let nextFault = fault
        fault = nil
        if nextFault == .unknownBeforeSave { throw launchTestFailure(.unknownOutcome) }
        if nextFault == .saveFailure { throw launchTestFailure(.persistenceFailure) }
        if nextFault == .unchangedRevision {
            return try ConfigSnapshot(id: current.id, scope: installationScope, settings: [], applicationLaunchState: state)
        }
        let nextID = ConfigSnapshotID(scope: current.id.scope, schemaVersion: current.schemaVersion,
                                      revision: try current.revision.successor())
        current = try ConfigSnapshot(id: nextID, scope: installationScope, settings: [], applicationLaunchState: state)
        saves += 1
        if nextFault == .unknownAfterSave { throw launchTestFailure(.unknownOutcome) }
        return current
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan { throw launchTestFailure(.unavailable) }
    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot { throw launchTestFailure(.unavailable) }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan { throw launchTestFailure(.unavailable) }
}

private actor TestLaunchVault: LaunchVaultObservationPort {
    private let presence: LaunchVaultObservation.Presence
    private var failure: FailureCode?
    init(_ presence: LaunchVaultObservation.Presence) { self.presence = presence }
    func setFailure(_ code: FailureCode?) { failure = code }

    func observeLaunchVault(_ request: LaunchVaultRequest) throws -> LaunchVaultObservation {
        if let failure { throw request.failure(failure) }
        return try LaunchVaultObservation(request: request, presence: presence, observedAt: request.requestedAt)
    }
}

private struct InvalidLaunchVault: LaunchVaultObservationPort {
    enum Variant: CaseIterable { case otherInstallation, previousRequest, otherRevision, futureObservation }
    let variant: Variant

    func observeLaunchVault(_ request: LaunchVaultRequest) throws -> LaunchVaultObservation {
        var id = request.configurationSnapshotID
        var operation = request.operationID
        var observedAt = request.requestedAt
        switch variant {
        case .otherInstallation:
            id = ConfigSnapshotID(scope: try Scope(installationID: InstallationID(launchUUID(20))),
                                  schemaVersion: id.schemaVersion, revision: id.revision)
        case .previousRequest: operation = OperationID(launchUUID(21))
        case .otherRevision:
            id = ConfigSnapshotID(scope: id.scope, schemaVersion: id.schemaVersion,
                                  revision: try id.revision.successor())
        case .futureObservation:
            observedAt = MonotonicInstant(uptimeNanoseconds: observedAt.uptimeNanoseconds + 1)
        }
        let other = try LaunchVaultRequest(operationID: operation, configurationSnapshotID: id,
                                          requestedAt: request.requestedAt, deadline: request.deadline)
        return try LaunchVaultObservation(request: other, presence: .empty, observedAt: observedAt)
    }
}

private actor HeldLaunchVault: LaunchVaultObservationPort {
    private var first: LaunchVaultRequest?
    private var entered: CheckedContinuation<LaunchVaultRequest, Never>?
    private var suspended: CheckedContinuation<Void, Never>?

    func observeLaunchVault(_ request: LaunchVaultRequest) async throws -> LaunchVaultObservation {
        if first == nil {
            let observation = try LaunchVaultObservation(request: request, presence: .itemsPresent, observedAt: request.requestedAt)
            await withCheckedContinuation { continuation in
                first = request
                suspended = continuation
                entered?.resume(returning: request)
                entered = nil
            }
            return observation
        }
        return try LaunchVaultObservation(request: request, presence: .itemsPresent, observedAt: request.requestedAt)
    }

    func waitForRead() async -> LaunchVaultRequest {
        if let first { return first }
        return await withCheckedContinuation { entered = $0 }
    }

    func release() {
        suspended?.resume()
        suspended = nil
    }
}

private actor TestLaunchRecovery: ResourceRecoveryCoordinatorPort {
    let installationID: InstallationID
    private(set) var calls = 0

    init(installationID: InstallationID) { self.installationID = installationID }

    func recover(_ request: ResourceRecoveryRequest) throws -> ResourceRecoveryReport {
        guard request.installationID == installationID else { throw launchTestFailure(.staleGeneration) }
        calls += 1
        return try ResourceRecoveryReport(installationID: installationID, coverage: .incomplete(.unavailable),
                                          findings: [], omittedFindingCount: 0)
    }
}

private final class LaunchTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 10)
    func now() -> MonotonicInstant { lock.withLock { instant } }
    func set(_ next: MonotonicInstant) { lock.withLock { instant = next } }
}

private func launchTestFailure(_ code: FailureCode) -> Failure {
    Failure(classification: FailureClassification(
        domain: .persistence, code: code, phase: .committing,
        retry: code == .unknownOutcome ? .afterReconciliation : .never,
        effectCertainty: code == .unknownOutcome ? .unknown : .unavailable,
        recoveryAction: code == .unknownOutcome ? .reconcileEffect : .none
    ))
}

private func launchUUID(_ last: UInt8) -> UUID {
    UUID(uuid: (0xB7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, last))
}

#if os(iOS)
private final class LaunchTestCredential: VaultSecretInputAccess, @unchecked Sendable {
    private let input: SecretInput
    private let lock = NSLock()
    private var bytes: Data?

    init(input: SecretInput, bytes: Data) {
        self.input = input
        self.bytes = bytes
    }

    func withSecretInput(_ input: SecretInput, authorization: VaultScope, at now: MonotonicInstant,
                         using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void) throws {
        guard input == self.input else { throw launchTestFailure(.invalidInput) }
        try input.validate(issuer: .appPresentation, consumer: authorization.owner, purpose: .accountCredential,
                           operation: authorization.operation, scope: authorization.scope,
                           generations: authorization.generations, at: now)
        try lock.withLock {
            guard let bytes else { throw launchTestFailure(.staleGeneration) }
            try bytes.withUnsafeBytes { try body($0, VaultInputBinding(issuer: .appPresentation)) }
            self.bytes = nil
        }
    }
}
#endif
