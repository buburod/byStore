@_spi(PrivateStore) import ByStoreDomain
@testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTANI0011Tests: XCTestCase {
    func testResetCommitsAfterRevokeAndDrainAndClearsOnlyAnisetteOverrides() async throws {
        let fixture = try ADIResetFixture()
        let stack = try await fixture.open()
        let prior = try await fixture.seed(in: stack)
        let settings = try await fixture.setHeaders(in: stack)
        let request = try fixture.request(for: prior, settings: settings, operation: 2, headers: .remove)
        let runtime = ADIRuntimeFixture()
        let decisions = ADIResetDecisions()
        let workflow = fixture.workflow(in: stack, runtime: runtime, decisions: decisions)

        let receipt = try await workflow.reset(request)
        let events = await runtime.events
        XCTAssertEqual(events, ["revoke", "drain"])
        let prompted = await decisions.prompted
        XCTAssertEqual(prompted, [request])
        XCTAssertEqual(receipt.reservation.request, request)
        XCTAssertEqual(receipt.stateRevision.rawValue, 2)
        XCTAssertEqual(receipt.generation.rawValue, 4)
        XCTAssertEqual(receipt.reservation.referencedADI, prior.adiBlobReference)

        let saved = try await stack.config.snapshot(fixture.settingScope)
        XCTAssertEqual(saved.id, receipt.settingsID)
        XCTAssertEqual(saved.revision.rawValue, settings.revision.rawValue + 1)
        XCTAssertNil(saved.setting(try SettingID("SET-012")))
        XCTAssertNil(saved.setting(try SettingID("SET-013")))
        XCTAssertEqual(saved.setting(try SettingID("SET-114")), settings.setting(try SettingID("SET-114")))
        let owner = try await stack.store.providerOwnerSnapshot(scope: request.context.scope, schema: stack.schema)
        let row = try XCTUnwrap(owner.rows.first)
        XCTAssertNil(row.state.adiIdentifierReference)
        XCTAssertNil(row.state.adiBlobReference)
        XCTAssertEqual(row.state.libraryManifestDigest, prior.libraryManifestDigest)
        XCTAssertEqual(row.state.provisioningStatus, .unprovisioned)
        XCTAssertEqual(row.state.scope.revision.generation, receipt.generation)

        let readback = try await stack.repository.readReset(request)
        XCTAssertEqual(readback, .committed(receipt))
        let hold = try await fixture.hold(in: stack, for: prior, operation: 1)
        let approval = try await stack.repository.authorizeHoldResolution(hold)
        XCTAssertEqual(approval.request, hold)
        let expired = MonotonicDeadline(instant: fixture.clock.now())
        await expect(.deadlineExceeded) { try await workflow.retire(receipt, deadline: expired) }
        let retired = try await workflow.retire(receipt, deadline: fixture.deadline)
        XCTAssertEqual(retired.reset, receipt)
        XCTAssertGreaterThan(retired.storeRevision, receipt.storeRevision)
        let released = try await stack.store.providerOwnerSnapshot(scope: request.context.scope, schema: stack.schema)
        XCTAssertEqual(released.rows.first?.state, row.state)
        XCTAssertTrue(released.bindings.isEmpty)
        let originalHold = try await fixture.hold(in: stack, for: prior, operation: 1)
        let resolved = try await stack.repository.authorizeHoldResolution(originalHold)
        XCTAssertEqual(resolved.request, originalHold)
        let retained = await fixture.vault.contains(try XCTUnwrap(prior.adiBlobReference))
        XCTAssertTrue(retained, "Logical retirement preserves physical material for M17 reconciliation.")

        let staleMaterial = try fixture.state(scope: row.state.scope, revision: 3)
        let staleWrite = try await stack.repository.prepare(staleMaterial, replacing: row.state.revision,
            operation: fixture.operation(3), deadline: fixture.deadline)
        await expect(.userRejected) { try await stack.repository.submit(staleWrite) }
        try await stack.store.close()

        let reopened = try await fixture.open()
        let reopenedWorkflow = fixture.workflow(in: reopened, runtime: runtime, decisions: decisions)
        let replay = try await reopenedWorkflow.reset(request)
        XCTAssertEqual(replay, receipt)
        let replayedRetirement = try await reopenedWorkflow.retire(receipt, deadline: fixture.deadline)
        XCTAssertEqual(replayedRetirement, retired)
        let replayEvents = await runtime.events
        XCTAssertEqual(replayEvents, events)
        try await reopened.store.close()
    }

    func testRetainedLastGoodNeverBecomesUsableAndRequiresVerifiedReplacement() async throws {
        let fixture = try ADIResetFixture()
        let stack = try await fixture.open()
        let prior = try await fixture.seed(in: stack)
        let settings = try await fixture.setHeaders(in: stack)
        let request = try fixture.request(for: prior, settings: settings, operation: 2,
                                          retention: .retainLastGoodADIUntilReplacement)
        let runtime = ADIRuntimeFixture()
        let workflow = fixture.workflow(in: stack, runtime: runtime, decisions: ADIResetDecisions())
        let receipt = try await workflow.reset(request)
        XCTAssertEqual(receipt.settingsID, settings.id)
        let observed = try await stack.store.providerOwnerSnapshot(scope: request.context.scope, schema: stack.schema)
        let retained = try XCTUnwrap(observed.rows.first?.state)
        XCTAssertEqual(retained.adiBlobReference, prior.adiBlobReference)
        XCTAssertNil(retained.usableADIReference)
        XCTAssertEqual(retained.provisioningStatus, .quarantined)
        let earlyHold = try await fixture.hold(in: stack, for: prior, operation: 2)
        await expect(.userRejected) { try await stack.repository.authorizeHoldResolution(earlyHold) }
        await expect(.userRejected) { try await workflow.retire(receipt, deadline: fixture.deadline) }

        let next = try fixture.state(scope: retained.scope, revision: 3, newMaterial: true)
        await expect(.unavailable) {
            try await stack.repository.prepare(next, replacing: retained.revision,
                                               operation: fixture.operation(3), deadline: fixture.deadline)
        }
        let unchanged = try await stack.store.providerOwnerSnapshot(scope: request.context.scope, schema: stack.schema)
        XCTAssertEqual(unchanged.rows.first?.state, retained)
        try await fixture.vault.stage(next)
        let replacement = try await stack.repository.prepare(next, replacing: retained.revision,
                                                             operation: fixture.operation(3), deadline: fixture.deadline)
        _ = try await stack.repository.submit(replacement)
        let proven = try await stack.store.providerOwnerSnapshot(scope: request.context.scope, schema: stack.schema)
        XCTAssertEqual(proven.rows.first?.state, next)
        XCTAssertNotNil(proven.rows.first?.state.usableADIReference)
        let hold = try await fixture.hold(in: stack, for: prior, operation: 2)
        let approval = try await stack.repository.authorizeHoldResolution(hold)
        XCTAssertEqual(approval.request, hold)
        let retired = try await workflow.retire(receipt, deadline: fixture.deadline)
        XCTAssertGreaterThan(retired.storeRevision, proven.revision.value)
        let released = try await stack.store.providerOwnerSnapshot(scope: request.context.scope, schema: stack.schema)
        XCTAssertEqual(released.rows.first?.state, next)
        XCTAssertEqual(Set(released.bindings.map { $0.identity.resourceID }),
                       Set([next.adiIdentifierReference, next.adiBlobReference].compactMap { $0?.id }))
        try await stack.store.close()
    }

    func testInterruptedDrainPreservesPendingReservationAndNeverRedispatches() async throws {
        let fixture = try ADIResetFixture()
        let stack = try await fixture.open()
        let prior = try await fixture.seed(in: stack)
        let settings = try await stack.config.snapshot(fixture.settingScope)
        let request = try fixture.request(for: prior, settings: settings, operation: 2)
        let runtime = ADIRuntimeFixture(drain: .interrupt)
        let workflow = fixture.workflow(in: stack, runtime: runtime, decisions: ADIResetDecisions())
        await expect(.unknownOutcome, certainty: .unknown) { try await workflow.reset(request) }
        let bound = try await stack.repository.readReset(request)
        guard case .reserved(let reserved) = bound else { return XCTFail("Missing interrupted attempt") }
        XCTAssertEqual(reserved.referencedADI, prior.adiBlobReference)
        let snapshot = try await stack.store.providerOwnerSnapshot(scope: request.context.scope, schema: stack.schema)
        XCTAssertEqual(snapshot.rows.first?.state, prior)
        await expect(.unavailable) {
            try await stack.repository.read(prior.scope, operation: fixture.operation(3), deadline: fixture.deadline)
        }
        try await stack.store.close()

        let reopened = try await fixture.open()
        let retry = fixture.workflow(in: reopened, runtime: runtime, decisions: ADIResetDecisions())
        let replay = try await retry.reconcile(request)
        XCTAssertEqual(replay, bound)
        await expect(.unknownOutcome) { try await retry.reset(request) }
        let events = await runtime.events
        XCTAssertEqual(events, ["revoke", "drain"])
        let unchanged = try await reopened.config.snapshot(fixture.settingScope)
        XCTAssertEqual(unchanged, settings)
        try await reopened.store.close()
    }

    func testCancelledDrainCannotPublishOrRepeatTheReset() async throws {
        let fixture = try ADIResetFixture()
        let stack = try await fixture.open()
        let prior = try await fixture.seed(in: stack)
        let settings = try await fixture.setHeaders(in: stack)
        let request = try fixture.request(for: prior, settings: settings, operation: 2, headers: .remove)
        let runtime = ADIRuntimeFixture { withUnsafeCurrentTask { $0?.cancel() } }
        let workflow = fixture.workflow(in: stack, runtime: runtime, decisions: ADIResetDecisions())
        let observer = Task { try await workflow.reset(request) }
        await expect(.cancelled, certainty: .partial) { try await observer.value }
        let readback = try await workflow.reconcile(request)
        guard case .reserved(let reserved) = readback else { return XCTFail("Cancel must retain the exact attempt") }
        XCTAssertEqual(reserved.referencedADI, prior.adiBlobReference)
        let owner = try await stack.store.providerOwnerSnapshot(scope: request.context.scope, schema: stack.schema)
        XCTAssertEqual(owner.rows.first?.state, prior)
        let saved = try await stack.config.snapshot(fixture.settingScope)
        XCTAssertEqual(saved, settings)
        await expect(.unknownOutcome, certainty: .unknown) { try await workflow.reset(request) }
        let calls = await runtime.events
        XCTAssertEqual(calls, ["revoke", "drain"])
        try await stack.store.close()
    }

    func testLostTerminalAcknowledgmentReturnsOnlyTheExactDurableReceipt() async throws {
        let fixture = try ADIResetFixture()
        let stack = try await fixture.open()
        let prior = try await fixture.seed(in: stack)
        let settings = try await stack.config.snapshot(fixture.settingScope)
        let request = try fixture.request(for: prior, settings: settings, operation: 2)
        let runtime = ADIRuntimeFixture { await stack.store.armFaultForTesting(.unknownAfterSave) }
        let receipt = try await fixture.workflow(in: stack, runtime: runtime, decisions: ADIResetDecisions()).reset(request)
        let observed = try await stack.repository.readReset(request)
        XCTAssertEqual(observed, .committed(receipt))

        let rebound = try fixture.request(for: prior, settings: settings, operation: 2,
                                          retention: .retainLastGoodADIUntilReplacement)
        await expect(.staleGeneration) { try await stack.repository.readReset(rebound) }
        let events = await runtime.events
        XCTAssertEqual(events, ["revoke", "drain"])
        try await stack.store.close()
    }

    func testFailedTerminalWritePreservesLastGoodAndDoesNotAuthorizeRetirement() async throws {
        let fixture = try ADIResetFixture()
        let stack = try await fixture.open()
        let prior = try await fixture.seed(in: stack)
        let settings = try await stack.config.snapshot(fixture.settingScope)
        let request = try fixture.request(for: prior, settings: settings, operation: 2)
        let runtime = ADIRuntimeFixture { await stack.store.armFaultForTesting(.saveFailedBeforeCommit) }
        await expect(.persistenceFailure, certainty: .partial) {
            try await fixture.workflow(in: stack, runtime: runtime, decisions: ADIResetDecisions()).reset(request)
        }
        let readback = try await stack.repository.readReset(request)
        guard case .reserved = readback else { return XCTFail("Failed commit cannot confirm retirement") }
        let priorOwner = try await stack.store.providerOwnerSnapshot(scope: request.context.scope, schema: stack.schema)
        XCTAssertEqual(priorOwner.rows.first?.state, prior)
        let hold = try await fixture.hold(in: stack, for: prior, operation: 1)
        await expect(.userRejected) { try await stack.repository.authorizeHoldResolution(hold) }
        try await stack.store.close()
    }

    func testRejectStaleConsentAndExpiredRequestBeforeReservationsOrRevocation() async throws {
        let fixture = try ADIResetFixture()
        let stack = try await fixture.open()
        let prior = try await fixture.seed(in: stack)
        let settings = try await stack.config.snapshot(fixture.settingScope)
        let request = try fixture.request(for: prior, settings: settings, operation: 2)
        let runtime = ADIRuntimeFixture()

        await expect(.userRejected) {
            try await fixture.workflow(in: stack, runtime: runtime, decisions: ADIResetDecisions(.reject)).reset(request)
        }
        await expect(.staleGeneration) {
            try await fixture.workflow(in: stack, runtime: runtime, decisions: ADIResetDecisions(.otherAttempt)).reset(request)
        }
        let expired = try fixture.request(for: prior, settings: settings, operation: 3,
                                           deadline: MonotonicDeadline(instant: fixture.clock.now()))
        await expect(.deadlineExceeded) {
            try await fixture.workflow(in: stack, runtime: runtime, decisions: ADIResetDecisions()).reset(expired)
        }
        let stored = try await stack.repository.readReset(request)
        let events = await runtime.events
        XCTAssertEqual(stored, .absent)
        XCTAssertTrue(events.isEmpty)
        XCTAssertFalse(String(reflecting: request).contains(fixture.settingScope.providerID?.rawValue ?? "private-fixture"))
        try await stack.store.close()
    }

    func testCompetingResetsCannotShareOnePriorStateAndLegacyStoreReopens() async throws {
        let fixture = try ADIResetFixture()
        let legacy = try await fixture.open(version: 15)
        let prior = try await fixture.seed(in: legacy)
        try await legacy.store.close()

        let upgraded = try await fixture.open()
        let settings = try await upgraded.config.snapshot(fixture.settingScope)
        let one = try fixture.request(for: prior, settings: settings, operation: 2)
        let two = try fixture.request(for: prior, settings: settings, operation: 3)
        _ = try await upgraded.repository.reserveReset(one, decisionID: DecisionID(adiID(80)))
        await expect(.unknownOutcome) {
            try await upgraded.repository.reserveReset(two, decisionID: DecisionID(adiID(81)))
        }
        let independent = try await upgraded.repository.readReset(two)
        XCTAssertEqual(independent, .absent)
        try await upgraded.store.close()
    }

    private func expect<T>(
        _ code: FailureCode, certainty: EffectCertainty? = nil,
        file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> T
    ) async {
        do {
            _ = try await body()
            XCTFail("Expected typed reset failure", file: file, line: line)
        } catch {
            let failure = error as? Failure
            XCTAssertEqual(failure?.code, code, file: file, line: line)
            if let certainty { XCTAssertEqual(failure?.effectCertainty, certainty, file: file, line: line) }
            XCTAssertFalse(String(reflecting: error).contains("private-adi-fixture"), file: file, line: line)
        }
    }
}

private final class ADIResetFixture: Sendable {
    struct Stack: Sendable {
        let store: PrivateStore
        let config: ConfigurationRepository
        let service: ConfigurationService
        let repository: AnisetteRepository
        let schema: StoreSchema
    }

    let root: URL
    let settingScope: SettingScope
    let provider: ProviderScope
    let generations = ContextGenerations(account: AccountGeneration(rawValue: 1))
    let clock = ADIResetClock()
    let vault = ADIResetVaultFixture()
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 20_000_000_000))

    init() throws {
        let installation = InstallationID(UUID())
        provider = ProviderScope(installationID: installation, owner: .account(AccountID(adiID(21))),
            revision: ProviderRevision(providerID: ProviderID("private-adi-fixture"),
                configurationRevision: ProviderConfigurationRevision(rawValue: 1), generation: ProviderGeneration(rawValue: 3)))
        settingScope = try SettingScope(identity: provider.protectedStorageScope(), providerID: provider.providerID)
        let base = ProcessInfo.processInfo.environment["BYSTORE_ANI0011_FIXTURE_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        root = base.appendingPathComponent("BSTANI0011-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func operation(_ id: UInt8) -> OperationIdentity {
        OperationIdentity(operationID: OperationID(adiID(id)), attemptID: AttemptID(adiID(30 + id)))
    }

    func open(version: UInt32 = 16) async throws -> Stack {
        let store = PrivateStore(rootURL: root, installationID: provider.installationID, clock: clock, writerAuthorized: true)
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: adiID(25)), version: version, minimumReadableVersion: 1)
        guard case .ready = try await store.open(schema) else { throw ADITestError.storeUnavailable }
        let settings = try SettingSchema(descriptors: ProviderSettings.configurationDescriptors())
        let repository = AnisetteRepository(store: store, schema: schema, clock: clock, vault: vault)
        let config = ConfigurationRepository(store: store, schema: schema, settingSchema: settings,
            currentGenerations: generations, clock: clock, generationFence: ConfigurationGenerationFenceCoordinator(
                initial: [settingScope.identity: generations], clock: clock))
        let service = try ConfigurationService(repository: config, schema: settings, ownerPorts: [])
        return Stack(store: store, config: config, service: service, repository: repository, schema: schema)
    }

    func state(scope: ProviderScope, revision: UInt64, newMaterial: Bool = false) throws -> ProviderStateSnapshot {
        func reference(_ id: UInt8) throws -> SecretRef {
            try SecretRef(id: adiID(id), owner: .anisette, purpose: .providerState, scope: scope.protectedStorageScope(),
                          generations: generations, protectionClass: .providerState)
        }
        return try ProviderStateSnapshot(stateID: ProviderStateID(adiID(53)), scope: scope,
            revision: ProviderStateRevision(rawValue: revision), provisioningStatus: .ready,
            adiIdentifierReference: reference(newMaterial ? 55 : 51), adiBlobReference: reference(newMaterial ? 56 : 52),
            libraryManifestDigest: SHA256Digest(bytes: Data(repeating: 3, count: 32)), protectedGenerations: generations)
    }

    func seed(in stack: Stack) async throws -> ProviderStateSnapshot {
        let state = try state(scope: provider, revision: 1)
        try await vault.stage(state)
        let mutation = try await stack.repository.prepare(state, replacing: nil, operation: operation(1), deadline: deadline)
        let receipt = try await stack.repository.submit(mutation)
        XCTAssertEqual(receipt.certainty, .confirmed)
        return state
    }

    func setHeaders(in stack: Stack) async throws -> ConfigSnapshot {
        let base = try await stack.config.snapshot(settingScope)
        let attempt = operation(4)
        let context = try FrozenContext(operationID: attempt.operationID, scope: settingScope.identity,
            configurationRevision: base.revision, generations: generations,
            deadline: OperationDeadline(instant: Date().addingTimeInterval(120)), interactionPolicy: .foreground)
        let changes: [SettingChange] = [
            .set(try SettingValue(string: "private-adi-fixture-client"),
                 for: SettingIdentity(id: try SettingID("SET-012"), scope: settingScope)),
            .set(try SettingValue(string: "private-adi-fixture-agent"),
                 for: SettingIdentity(id: try SettingID("SET-013"), scope: settingScope)),
            .set(SettingValue(stringMap: try SettingStringMap(entries: [.init(key: "clientInfo", value: "private-observation")])),
                 for: SettingIdentity(id: try SettingID("SET-114"), scope: settingScope))
        ]
        let draft = try ConfigDraft(scope: settingScope, baseSnapshotID: base.id, context: context, changes: changes)
        let plan = try await stack.config.preview(draft, expectedRevision: base.revision.rawValue)
        let decision = try DecisionRequest(id: DecisionID(adiID(60)), operationID: attempt.operationID,
            attemptID: attempt.attemptID, generations: generations, deadline: deadline, choices: [.approve, .reject])
        let answer = DecisionAnswer(requestID: decision.id, operationID: attempt.operationID,
            attemptID: attempt.attemptID, generations: generations, choice: .approve)
        let validation = DecisionValidationContext(operationID: attempt.operationID, attemptID: attempt.attemptID,
                                                    generations: generations)
        let authorization = try ConfigurationChangeAuthorization(plan: plan, request: decision, answer: answer,
            validationContext: validation, at: clock.now(), expiresAt: context.deadline.instant)
        return try await stack.config.commit(plan.authorizing(authorization, at: Date()))
    }

    func request(
        for prior: ProviderStateSnapshot, settings: ConfigSnapshot, operation id: UInt8,
        retention: ADIRetention = .removeADIAndIdentifierKeepConfiguration,
        headers: ScopedMaterialRetention = .retainWithinOwnerScope, deadline: MonotonicDeadline? = nil
    ) throws -> ADIResetRequest {
        let attempt = operation(id)
        let context = try FrozenContext(operationID: attempt.operationID, scope: settingScope.identity,
            configurationRevision: settings.revision, generations: generations,
            deadline: OperationDeadline(instant: Date().addingTimeInterval(120)), interactionPolicy: .foreground)
        return try ADIResetRequest(provider: prior.scope, expectedStateRevision: prior.revision, mode: .remote,
            retention: retention, headers: headers, settingsScope: settingScope, settingsID: settings.id,
            context: context, operation: attempt, deadline: deadline ?? self.deadline)
    }

    func workflow(in stack: Stack, runtime: ADIRuntimeFixture, decisions: ADIResetDecisions) -> AdiResetAndRetention {
        AdiResetAndRetention(state: stack.repository, runtime: runtime, configuration: stack.service,
                             decisions: decisions, clock: clock)
    }

    func hold(in stack: Stack, for prior: ProviderStateSnapshot, operation id: UInt8) async throws -> RecoveryHoldResolutionRequest {
        let resource = try ADIResetVaultFixture.resource(for: XCTUnwrap(prior.adiBlobReference), scope: prior.scope)
        let revision = try await stack.store.recoveryStoreRevision(schema: stack.schema)
        return try RecoveryHoldResolutionRequest(owner: .anisette, resource: resource, subject: .operation(operation(id)),
            expectedStoreRevision: revision, resolutionAttemptID: adiID(74))
    }
}

private struct ADIResetClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 10) }
}

private enum ADITestError: Error { case storeUnavailable, unexpectedDecision }

private actor ADIResetDecisions: DecisionPort {
    enum Response { case approve, reject, otherAttempt }
    let response: Response
    private(set) var prompted: [ADIResetRequest] = []

    init(_ response: Response = .approve) { self.response = response }

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        throw ADITestError.unexpectedDecision
    }

    func request(_ prompt: ADIResetConsentPrompt, interaction: InteractionPolicy) async -> DecisionAnswer {
        prompted.append(prompt.reset)
        let request = prompt.request
        return DecisionAnswer(requestID: request.id, operationID: request.operationID,
            attemptID: response == .otherAttempt ? AttemptID(adiID(79)) : request.attemptID,
            generations: request.generations, choice: response == .reject ? .reject : .approve)
    }
}

private actor ADIRuntimeFixture: ADIResetRuntime {
    enum Drain { case success, interrupt }
    private let drain: Drain
    private let onDrain: @Sendable () async -> Void
    private(set) var events: [String] = []

    init(drain: Drain = .success, onDrain: @escaping @Sendable () async -> Void = {}) {
        self.drain = drain
        self.onDrain = onDrain
    }

    func revokeForReset(_ request: ADIResetRequest) async throws -> ADIResetRevocation {
        events.append("revoke")
        return try ADIResetRevocation(request: request, nextGeneration: request.provider.revision.generation.successor())
    }

    func drainForReset(_ revocation: ADIResetRevocation) async throws -> ADIResetDrain {
        events.append("drain")
        if drain == .interrupt { throw revocation.request.failure(.unknownOutcome, certainty: .unknown) }
        await onDrain()
        return ADIResetDrain(revocation: revocation)
    }
}

private actor ADIResetVaultFixture: ProviderVaultMetadataReading {
    private var resources: [UUID: RecoveryResource] = [:]
    private var revision: UInt64 = 0

    static func resource(for reference: SecretRef, scope: ProviderScope) throws -> RecoveryResource {
        let partition = try RecoveryPartition(family: .anisetteState, scope: scope.protectedStorageScope(), storage: .vault)
        let digest = try ScopedVault.recoveryNamespaceDigest(for: .provider(scope.stateKey))
        return try RecoveryResource(partition: partition, reference: .vault(reference, namespaceDigest: digest))
    }

    func stage(_ state: ProviderStateSnapshot) throws {
        for reference in [state.adiIdentifierReference, state.adiBlobReference].compactMap({ $0 }) {
            resources[reference.id] = try Self.resource(for: reference, scope: state.scope)
        }
        revision += 1
    }

    func contains(_ reference: SecretRef) -> Bool { resources[reference.id] != nil }

    func recoveryMetadataInventoryPage(
        partition: RecoveryPartition, registeredBindings: [RecoveryPhysicalResourceIdentity],
        afterAccount: String?, limit: Int
    ) async throws -> ScopedVaultRecoveryMetadataPage {
        let rows = resources.values.filter {
            $0.key.partition == partition && $0.key.id.uuidString > (afterAccount ?? "")
        }.sorted { $0.key.id.uuidString < $1.key.id.uuidString }
        let slice = rows.prefix(limit)
        let entries = try slice.map { try RecoveryStorageEntry(resource: $0, state: .stored, generation: .current, lease: .unleased) }
        return ScopedVaultRecoveryMetadataPage(entries: entries, revision: revision,
            nextAccount: rows.count > limit ? slice.last?.key.id.uuidString : nil, scannedCount: UInt64(slice.count),
            leaseEpoch: 1, protectionEpoch: 1, metadataEpoch: revision, issue: nil)
    }
}

private func adiID(_ value: UInt8) -> UUID {
    UUID(uuid: (0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 4, value))
}
