import Foundation
import Security
import XCTest
@testable import ByStore
import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure

final class BSTAPP0037Tests: XCTestCase {
    func testFreshAndReopenedStoreShareOneDurableInstallationAndPreserveVault() async throws {
        let fixture = try StartupStoreFixture()
        let app = try fixture.composition()
        let result = try await app.observe(StartupStoreFixture.launch)
        let first = try blockedLifecycle(result)
        let binding = try fixture.binding()
        let scope = try SettingScope(installationID: binding.installationID)
        let repository = try fixture.configuration(binding)
        let committed = try await repository.snapshot(scope)

        XCTAssertEqual(result.launchSnapshot.schemaReadiness, .ready)
        XCTAssertEqual(result.launchSnapshot.configurationReadiness, .notReady)
        XCTAssertTrue(first.firstLaunchIdentity.isFirstLaunch)
        XCTAssertEqual(first.firstLaunchIdentity.vault.presence, .itemsPresent)
        XCTAssertEqual(first.configurationSnapshotID, committed.id)
        XCTAssertEqual(first.launchState, committed.applicationLaunchState)
        XCTAssertEqual(committed.revision.rawValue, 1)
        XCTAssertTrue(committed.settings.isEmpty)
        XCTAssertEqual(first.recoveryReport.installationID, binding.installationID)
        XCTAssertTrue(first.recoveryReport.isPendingRecovery)
        XCTAssertEqual(fixture.storeCalls, 1)

        let preview = try await repository.preview(fixture.verbosityDraft(committed), expectedRevision: 1)
        let plan = try fixture.approve(preview)
        await expectFailure(.unavailable) { try await repository.commit(plan) }
        XCTAssertThrowsError(try PrivateStore.applicationStartup(rootURL: fixture.root, clock: fixture.clock)) {
            XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
        }
        let unchanged = try await repository.snapshot(scope)
        XCTAssertEqual(unchanged, committed)
        try await binding.store.close()

        let reopened = try fixture.composition()
        let restored = try blockedLifecycle(await reopened.observe(StartupStoreFixture.launch))
        let newBinding = try fixture.binding()
        XCTAssertEqual(newBinding.installationID, binding.installationID)
        XCTAssertEqual(newBinding.schema.id, binding.schema.id)
        XCTAssertEqual(restored.configurationSnapshotID, committed.id)
        XCTAssertEqual(restored.launchState, first.launchState)
        XCTAssertFalse(restored.firstLaunchIdentity.isFirstLaunch)
        XCTAssertEqual(restored.firstLaunchIdentity.vault.presence, .itemsPresent)
        XCTAssertTrue(restored.recoveryReport.isPendingRecovery)
        XCTAssertEqual(fixture.storeCalls, 2)
        XCTAssertEqual(fixture.keychain.mutations, 0)
        try await newBinding.store.close()
    }

    func testSupportedWriterUpgradeRestoresTheSavedConfigurationBeforeRecovery() async throws {
        let fixture = try StartupStoreFixture()
        let installation = InstallationID(UUID())
        let oldSchema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()),
                                        version: PrivateStore.portalCertificateWriterSchemaVersion,
                                        minimumReadableVersion: 1)
        let oldStore = PrivateStore(rootURL: fixture.root, installationID: installation,
                                    clock: fixture.clock, writerAuthorized: true)
        let oldRepository = try fixture.configuration(for: installation, schema: oldSchema, store: oldStore)
        let scope = try SettingScope(installationID: installation)
        let initial = try await oldRepository.snapshot(scope)
        let preview = try await oldRepository.preview(fixture.verbosityDraft(initial), expectedRevision: 0)
        let saved = try await oldRepository.commit(fixture.approve(preview))
        XCTAssertEqual(saved.revision.rawValue, 1)
        try await oldStore.close()

        let result = try await fixture.composition().observe(StartupStoreFixture.launch)
        guard case .admissionBlocked(let writerRevision, let lifecycle) = result else {
            return XCTFail("Supported writer migration did not resume startup")
        }
        let binding = try fixture.binding()
        let repository = try fixture.configuration(binding)
        let restored = try await repository.snapshot(scope)
        XCTAssertEqual(binding.schema.id, oldSchema.id)
        XCTAssertEqual(binding.installationID, installation)
        XCTAssertEqual(writerRevision.schemaVersion, PrivateStore.configurationWriterSchemaVersion)
        XCTAssertEqual(lifecycle.configurationSnapshotID, restored.id)
        XCTAssertEqual(restored.revision.rawValue, 2)
        XCTAssertEqual(restored.settings, saved.settings)
        XCTAssertEqual(restored.providerRegistry, saved.providerRegistry)
        XCTAssertTrue(lifecycle.recoveryReport.isPendingRecovery)
        XCTAssertEqual(fixture.keychain.mutations, 0)
        try await binding.store.close()
    }

    func testUncertainOwnerGenerationSurvivesReopenWithoutReadbackOrRedispatch() async throws {
        let fixture = try StartupStoreFixture()
        let initialApp = try fixture.composition()
        let initial = try blockedLifecycle(await initialApp.observe(StartupStoreFixture.launch))
        let binding = try fixture.binding()
        let registration = ConfigurationGenerationRegistration(owner: .accounts, authorityID: UUID(), instanceID: UUID())
        let original = StartupReadOnlyGenerationOwner(registration)
        let token = try await initialApp.registerGenerationOwner(ApplicationGenerationOwnerRegistration(authority: original))
        let before = try await binding.store.configurationGenerationCheckpoint()
        let account = try Scope(installationID: binding.installationID, accountID: AccountID(UUID()))
        let previous = ConfigurationGenerationOwnerState(
            scope: account, generations: ContextGenerations(account: AccountGeneration(rawValue: 1)), ownerRevision: 0
        )
        let next = ConfigurationGenerationOwnerState(
            scope: account, generations: ContextGenerations(account: AccountGeneration(rawValue: 2)), ownerRevision: 1
        )
        let intent = ConfigurationGenerationIntent(
            schemaID: binding.schema.id.rawValue, writerVersion: binding.schema.version, registration: registration,
            operation: OperationIdentity(operationID: OperationID(UUID()), attemptID: AttemptID(UUID())),
            previous: previous, proposed: next, expectedStoreRevision: before.storeRevision.value,
            expectedAdmissionRevision: before.state.admissionRevision
        )
        let prepared = try await binding.store.beginConfigurationGenerationTransition(
            intent, registrationToken: token,
            deadline: MonotonicDeadline.after(nanoseconds: 20_000_000_000, using: fixture.clock)
        )
        _ = try await binding.store.dispatchConfigurationGenerationTransition(prepared)
        try await binding.store.markConfigurationGenerationUnknown(intent, registrationToken: token)
        let unresolved = try await binding.store.configurationGenerationCheckpoint()
        XCTAssertEqual(unresolved.state.pending?.phase, .unknown)
        try await binding.store.close()

        let restarted = try fixture.composition()
        let observed = try blockedLifecycle(await restarted.observe(StartupStoreFixture.launch))
        XCTAssertEqual(observed.configurationSnapshotID, initial.configurationSnapshotID)
        XCTAssertEqual(observed.launchState, initial.launchState)
        let reopened = try fixture.binding()
        let replacement = StartupReadOnlyGenerationOwner(ConfigurationGenerationRegistration(
            owner: .accounts, authorityID: registration.authorityID, instanceID: UUID()
        ))
        _ = try await restarted.registerGenerationOwner(ApplicationGenerationOwnerRegistration(authority: replacement))
        let result = try await restarted.observe(StartupStoreFixture.launch)
        XCTAssertEqual(result.launchSnapshot.configurationReadiness, .notReady)
        let pending = try await reopened.store.configurationGenerationCheckpoint()
        let readbacks = await replacement.readbacks
        XCTAssertEqual(pending.state.pending, unresolved.state.pending)
        XCTAssertEqual(pending.storeRevision, unresolved.storeRevision)
        XCTAssertEqual(readbacks, 0)
        XCTAssertEqual(fixture.keychain.mutations, 0)
        try await reopened.store.close()
    }

    func testLockedProtectionStopsBeforeStorageAndVault() async throws {
        let fixture = try StartupStoreFixture()
        let app = try fixture.composition(protectedDataAvailable: false)
        let result = try await app.observe(StartupStoreFixture.launch)
        guard case .storageBlocked(.locked(let failure)) = result else {
            return XCTFail("Locked data must stop before startup composition")
        }
        XCTAssertEqual(failure.code, .unavailable)
        XCTAssertEqual(result.launchSnapshot.schemaReadiness, .notReady)
        XCTAssertEqual(fixture.storeCalls, 0)
        XCTAssertEqual(fixture.keychain.observations, 0)
        XCTAssertEqual(fixture.keychain.mutations, 0)
    }

    func testCorruptOrMissingPrimaryDoesNotReplacePersistedStorage() async throws {
        for file in [StoreMigrator.storeFileName, StoreMigrator.storeFileName + "-wal"] {
            let fixture = try StartupStoreFixture()
            let persisted = fixture.root.appendingPathComponent(file)
            let bytes = Data("corrupt-private-store-fixture".utf8)
            try bytes.write(to: persisted)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: persisted.path)
            let app = try fixture.composition()
            let result = try await app.observe(StartupStoreFixture.launch)
            guard case .storageBlocked(.corrupt(let failure)) = result else {
                return XCTFail("Corrupt or incomplete storage must remain blocked")
            }
            XCTAssertEqual(failure.code, .integrityFailure)
            XCTAssertEqual(result.launchSnapshot.schemaReadiness, .notReady)
            XCTAssertEqual(fixture.keychain.observations, 0)
            XCTAssertEqual(fixture.keychain.mutations, 0)
            XCTAssertEqual(try Data(contentsOf: persisted), bytes)
            if file.hasSuffix("-wal") {
                XCTAssertFalse(FileManager.default.fileExists(
                    atPath: fixture.root.appendingPathComponent(StoreMigrator.storeFileName).path
                ))
            }
        }
    }

    func testConcurrentObserversSharePhysicalOpenAndRetireOlderCallback() async throws {
        let fixture = try StartupStoreFixture()
        let barrier = PrivateStoreOpenBarrier()
        let app = try fixture.composition(openBarrier: barrier)
        let first = Task { try await app.observe(StartupStoreFixture.launch) }
        await barrier.waitUntilEntered()
        XCTAssertEqual(fixture.storeCalls, 1)
        XCTAssertEqual(fixture.keychain.observations, 0)
        let next = Task { try await app.observe(StartupStoreFixture.launch) }
        // Supersession happens on admission, before the underlying open is released.
        await expectFailure(.staleGeneration) { try await first.value }
        await barrier.release()
        let observed = try blockedLifecycle(await next.value)
        XCTAssertEqual(observed.configurationSnapshotID.revision.rawValue, 1)
        XCTAssertEqual(fixture.storeCalls, 1)
        XCTAssertEqual(fixture.keychain.observations, 1)
        let binding = try fixture.binding()
        try await binding.store.close()
    }

    func testPartialOwnerReplacementObservesExactViewAndPreservesJournal() async throws {
        let fixture = try StartupStoreFixture()
        let app = try fixture.composition()
        let boot = try blockedLifecycle(await app.observe(StartupStoreFixture.launch))
        let binding = try fixture.binding()
        let scope = try Scope(installationID: binding.installationID)
        let partition = try RecoveryPartition(family: .backupState, scope: scope, storage: .vault)
        let journal = OperationJournalStore(store: binding.store, schema: binding.schema)
        let operation = try await fixture.admitOperation(journal, partition: partition,
                                                   revision: boot.configurationSnapshotID.revision)
        let read = JournalCommand.read(operation, scope: scope, generations: ContextGenerations(),
                                      after: EventSequence(rawValue: 0))
        let saved = try await journal.journal(read, owner: .appManagement)
        let storageRevision = try await binding.store.recoveryStoreRevision(schema: binding.schema)

        let original = StartupReadOnlyOwner()
        let registered = try fixture.registration(original, partition: partition, revision: 1)
        try await app.registerRecoveryOwner(registered)
        let overlapping = try fixture.registration(StartupReadOnlyOwner(), partition: partition, revision: 2)
        await expectFailure(.unavailable) { try await app.registerRecoveryOwner(overlapping) }
        let observed = try blockedLifecycle(await app.observe(StartupStoreFixture.launch))
        XCTAssertEqual(observed.configurationSnapshotID, boot.configurationSnapshotID)
        XCTAssertTrue(observed.recoveryReport.isPendingRecovery)
        XCTAssertEqual(observed.recoveryReport.coverage, .incomplete(.locked))
        XCTAssertTrue(observed.recoveryReport.findings.contains(.inventory(.partitions, .partial)))
        XCTAssertTrue(observed.recoveryReport.findings.contains(.inventory(.storage(partition), .locked)))
        let firstQueries = await original.queries
        XCTAssertEqual(firstQueries.count, 1)
        XCTAssertEqual(firstQueries.first?.query.target, .owner(partition))
        XCTAssertEqual(firstQueries.first?.query.view.revision, storageRevision)

        try await app.retireRecoveryOwner(registered.id)
        let replacement = StartupReadOnlyOwner()
        let stale = try fixture.registration(replacement, partition: partition, revision: 1)
        await expectFailure(.staleGeneration) { try await app.registerRecoveryOwner(stale) }
        let latest = try fixture.registration(replacement, partition: partition, revision: 2)
        try await app.registerRecoveryOwner(latest)
        let restarted = try blockedLifecycle(await app.observe(StartupStoreFixture.launch))
        XCTAssertEqual(restarted.configurationSnapshotID, boot.configurationSnapshotID)
        XCTAssertTrue(restarted.recoveryReport.isPendingRecovery)
        let lastQueries = await replacement.queries
        let previousCount = await original.queries.count
        let stillSaved = try await journal.journal(read, owner: .appManagement)
        let stillCurrent = try await binding.store.recoveryStoreRevision(schema: binding.schema)
        XCTAssertEqual(lastQueries.first?.query.view.revision, storageRevision)
        XCTAssertEqual(previousCount, 1)
        XCTAssertEqual(stillSaved, saved)
        XCTAssertEqual(stillCurrent, storageRevision)
        XCTAssertEqual(fixture.keychain.mutations, 0)
        try await binding.store.close()
    }

    private func blockedLifecycle(_ result: BootDependencyResult) throws -> AppShellLifecycleSnapshot {
        guard case .admissionBlocked(_, let lifecycle) = result else {
            throw StartupFixtureError.unexpectedResult
        }
        return lifecycle
    }

    private func expectFailure<T>(_ code: FailureCode, _ work: () async throws -> T) async {
        do {
            _ = try await work()
            XCTFail("Expected failure \(code)")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code)
        } catch {
            XCTFail("Expected typed failure, got \(error)")
        }
    }
}

private enum StartupFixtureError: Error { case unexpectedResult, missingBinding }

private final class StartupStoreFixture: @unchecked Sendable {
    static let launch = LaunchInput(sceneReason: .processStart, pendingAction: nil)
    let root: URL
    let clock = StartupFixtureClock()
    let keychain = StartupReadOnlyKeychain()

    private let lock = NSLock()
    private var latest: PrivateStore.ApplicationBinding?
    private var opens = 0

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("BSTAPP0037-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var storeCalls: Int { lock.withLock { opens } }

    func binding() throws -> PrivateStore.ApplicationBinding {
        try lock.withLock {
            guard let latest else { throw StartupFixtureError.missingBinding }
            return latest
        }
    }

    func composition(protectedDataAvailable: Bool = true, openBarrier: PrivateStoreOpenBarrier? = nil) throws
        -> RecoveryStartupComposition {
        try RecoveryStartupComposition(
            clock: clock,
            makeStore: {
                self.lock.withLock { self.opens += 1 }
                let binding = try PrivateStore.applicationStartup(rootURL: self.root, clock: self.clock,
                                                                  openBarrier: openBarrier)
                self.lock.withLock { self.latest = binding }
                return binding
            },
            makeVault: { try ScopedVault(keychain: self.keychain, clock: $0) },
            makeFiles: { ProtectedFileStore(rootURL: self.root.appendingPathComponent("ProtectedFiles"),
                                            installationID: $0, clock: $1) },
            checkProtection: { protectedDataAvailable }
        )
    }

    func configuration(_ binding: PrivateStore.ApplicationBinding) throws -> ConfigurationRepository {
        try configuration(for: binding.installationID, schema: binding.schema, store: binding.store)
    }

    func configuration(for installation: InstallationID, schema: StoreSchema, store: PrivateStore) throws
        -> ConfigurationRepository {
        let scope = try SettingScope(installationID: installation)
        return ConfigurationRepository(
            store: store, schema: schema,
            settingSchema: try SettingSchema(descriptors: M18Settings.configurationDescriptors()),
            currentGenerations: { _ in ContextGenerations() }, clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: ContextGenerations()], clock: clock)
        )
    }

    func verbosityDraft(_ base: ConfigSnapshot) throws -> ConfigDraft {
        let setting = SettingIdentity(id: try SettingID(M18Settings.sideStoreVerboseLoggingSettingID), scope: base.scope)
        let context = try FrozenContext(operationID: OperationID(UUID()), scope: base.scope.identity,
                                        configurationRevision: base.revision, generations: ContextGenerations(),
                                        deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)),
                                        interactionPolicy: .foreground)
        return try ConfigDraft(scope: base.scope, baseSnapshotID: base.id, context: context,
                               changes: [.set(SettingValue(boolean: true), for: setting)])
    }

    func approve(_ plan: ChangePlan) throws -> ChangePlan {
        let attempt = AttemptID(plan.id)
        let now = clock.now()
        let request = try DecisionRequest(
            id: DecisionID(UUID()), operationID: plan.validation.context.operationID, attemptID: attempt,
            generations: ContextGenerations(),
            deadline: MonotonicDeadline(instant: now.advanced(byNanoseconds: 10_000_000_000)),
            choices: [.approve, .reject]
        )
        let answer = DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: attempt,
                                    generations: request.generations, choice: .approve)
        let validation = DecisionValidationContext(operationID: request.operationID, attemptID: attempt,
                                                   generations: request.generations)
        let approval = try ConfigurationChangeAuthorization(
            plan: plan, request: request, answer: answer, validationContext: validation,
            at: now, expiresAt: Date(timeIntervalSinceNow: 30)
        )
        return try plan.authorizing(approval, at: Date())
    }

    func registration(_ owner: StartupReadOnlyOwner, partition: RecoveryPartition,
                      revision: UInt64) throws -> RecoveryOwnerAuthorityRegistration {
        try RecoveryOwnerAuthorityRegistration(id: UUID(), instanceID: UUID(), owner: owner.owner,
                                               families: [partition.family], scopes: [partition.scope], partitions: [partition],
                                               operations: [.holdResolution], registrationRevision: revision, port: owner)
    }

    func admitOperation(_ journal: OperationJournalStore, partition: RecoveryPartition,
                        revision: ConfigurationRevision) async throws -> OperationID {
        let scope = partition.scope
        let generations = ContextGenerations()
        let reference = SecretRef(id: UUID(), owner: .backup, purpose: .backup, scope: scope,
                                  generations: generations, protectionClass: .backupMaterial)
        let digest = try SHA256Digest(bytes: Data(repeating: 0x37, count: 32))
        let resource = try RecoveryResource(partition: partition, reference: .vault(reference, namespaceDigest: digest))
        let operation = OperationID(UUID())
        let context = try FrozenContext(operationID: operation, scope: scope,
                                        configurationRevision: revision, generations: generations,
                                        deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)),
                                        interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: .install, context: context, requestID: RequestID(UUID()),
                                     version: OperationPlanVersion(revision: 1, digest: digest),
                                     deadline: MonotonicDeadline.after(nanoseconds: 20_000_000_000, using: clock))
        let initial = try OperationSnapshot(plan: plan, attemptID: AttemptID(UUID()))
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
                                      recovery: JournalRecoveryMetadata(operationResources: .replace([resource])))
        return operation
    }
}

private struct StartupFixtureClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 10_000) }
}

private final class StartupReadOnlyKeychain: ScopedVaultKeychainClient, @unchecked Sendable {
    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "com.bystore.bstapp0037.fixture")
    private let lock = NSLock()
    private var writes = 0
    private var presenceReads = 0

    var mutations: Int { lock.withLock { writes } }
    var observations: Int { lock.withLock { presenceReads } }

    func launchPresenceStatus() -> OSStatus {
        lock.withLock { presenceReads += 1 }
        return errSecSuccess
    }

    func inventoryMetadata(afterAccount: String?, limit: Int) -> ScopedVaultKeychainInventoryResult {
        .failure(errSecInteractionNotAllowed)
    }

    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        lock.withLock { writes += 1 }
        XCTFail("Startup must not add protected material")
        return .status(errSecUnimplemented)
    }

    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        XCTFail("Startup must not read secret bytes")
        return .failure(errSecUnimplemented)
    }

    func delete(account: String) -> OSStatus {
        lock.withLock { writes += 1 }
        XCTFail("Startup must not remove protected material")
        return errSecUnimplemented
    }
}

private actor StartupReadOnlyOwner: ResourceOwnerRecoveryPort {
    nonisolated let owner = ProtectedValueOwner.backup
    private(set) var queries: [RecoveryInventoryRequest] = []

    func inventory(_ request: RecoveryInventoryRequest) throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        queries.append(request)
        return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unavailable))
    }

    func approveCleanup(_ proposal: ResourceCleanupProposal, proposed: ResourceCleanupReceipt,
                        deadline: MonotonicDeadline) throws -> ResourceCleanupOwnerApprovalResult {
        XCTFail("Startup must not approve or dispatch cleanup")
        throw StartupFixtureError.unexpectedResult
    }

    func revokeCleanup(_ expected: ResourceCleanupReceipt) throws -> ResourceCleanupReceipt {
        XCTFail("Startup must not change an owner's cleanup approval")
        throw StartupFixtureError.unexpectedResult
    }
}

private actor StartupReadOnlyGenerationOwner: ConfigurationGenerationOwnerAuthority {
    nonisolated let registration: ConfigurationGenerationRegistration
    private(set) var readbacks = 0

    init(_ registration: ConfigurationGenerationRegistration) { self.registration = registration }

    func readback(of intent: ConfigurationGenerationIntent) throws -> ConfigurationGenerationReadback {
        readbacks += 1
        return try .notStarted(intentDigest: intent.digest(), state: intent.previous,
                               observationDigest: String(repeating: "f", count: 64))
    }
}
