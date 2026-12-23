import Foundation
import Security
import XCTest
@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure

final class BSTPST0007Tests: XCTestCase {
    func testExplicitVaultSelectionAndCanonicalBounds() throws {
        let account = try P7Fixture.accountScope()
        let credential = try P7Fixture.target(.accountCredentials, scope: account, seed: 1)
        let anisette = try P7Fixture.target(.anisetteState, scope: account, seed: 2)
        let signing = try P7Fixture.target(.signingKeys, scope: P7Fixture.teamScope(), seed: 3)
        let foreign = try P7Fixture.target(.accountCredentials, scope: P7Fixture.accountScope(installation: 45), seed: 4)
        let revision = try P7Fixture.revision()
        func request(_ selection: KeychainMaintenance.Selection, _ targets: [ResourceCleanupIdentity]) throws
            -> KeychainMaintenance.Request {
            try .init(selection: selection, targets: targets, expectedRevision: revision, deadline: P7Fixture.deadline)
        }

        XCTAssertEqual(try request(.signIn(keepAnisetteData: true), [credential]).targets, [credential])
        XCTAssertEqual(try request(.signIn(keepAnisetteData: false), [credential, anisette]).targets, [credential, anisette])
        XCTAssertEqual(try request(.signing, [signing]).targets, [signing])
        XCTAssertEqual(try request(.service, [credential, anisette, signing]).targets, [credential, anisette, signing])
        for (selection, targets) in [
            (KeychainMaintenance.Selection.signIn(keepAnisetteData: true), [credential, anisette]),
            (.signing, [credential]),
            (.service, [credential, foreign])
        ] {
            XCTAssertThrowsError(try request(selection, targets)) { p7AssertFailure($0, .userRejected) }
        }

        let file = try ProtectedFileReference(
            id: P7Fixture.id(161), rootID: P7Fixture.id(162), owner: .backup,
            operation: P7Fixture.operation(2), scope: account, generations: P7Fixture.accountGenerations(),
            digest: P7Fixture.digest, byteCount: 1, revision: 1
        )
        let fileResource = try RecoveryResource(
            partition: RecoveryPartition(family: .backupState, scope: account, storage: .files(rootID: file.rootID)),
            reference: .file(file)
        )
        let fileTarget = try ResourceCleanupIdentity(resource: fileResource, operation: P7Fixture.operation(3))
        XCTAssertThrowsError(try request(.service, [fileTarget])) { p7AssertFailure($0, .userRejected) }

        let duplicate = try ResourceCleanupIdentity(resource: credential.resource, operation: P7Fixture.operation(9))
        let duplicateOperation = try ResourceCleanupIdentity(resource: signing.resource, operation: credential.operation)
        let duplicateAttempt = try ResourceCleanupIdentity(
            resource: signing.resource,
            operation: OperationIdentity(
                operationID: signing.operation.operationID, attemptID: credential.operation.attemptID,
                requestID: signing.requestID
            )
        )
        let duplicateRequest = try ResourceCleanupIdentity(
            resource: signing.resource,
            operation: OperationIdentity(
                operationID: signing.operation.operationID, attemptID: signing.operation.attemptID,
                requestID: credential.requestID
            )
        )
        for invalid in [[], [credential, duplicate], [credential, duplicateOperation],
                        [credential, duplicateAttempt], [credential, duplicateRequest]] {
            XCTAssertThrowsError(try request(.service, invalid)) { p7AssertFailure($0, .invalidInput) }
        }
        let boundary = try (1...129).map { try P7Fixture.target(.accountCredentials, scope: account, seed: $0) }
        XCTAssertEqual(try request(.service, Array(boundary.prefix(128))).targets.count, 128)
        XCTAssertThrowsError(try request(.service, boundary)) { p7AssertFailure($0, .invalidInput) }

        let scopedRevision = try StoreRevision(
            schemaID: revision.schemaID, schemaVersion: revision.schemaVersion, scope: account,
            generations: P7Fixture.accountGenerations(), value: 1
        )
        XCTAssertThrowsError(try KeychainMaintenance.Request(
            selection: .service, targets: [credential], expectedRevision: scopedRevision, deadline: P7Fixture.deadline
        )) { p7AssertFailure($0, .invalidInput) }
    }

    func testPartialBatchPreservesImportedKeyAndUntouchedTargetsAcrossReopen() async throws {
        try await withFixture(deleteFault: .retain(2)) { fixture in
            let request = try await fixture.request(targets: fixture.credentials)
            let result = await fixture.perform(request)
            XCTAssertEqual(result.completed.map(\.identity), Array(fixture.credentials.prefix(1)))
            guard case .recorded(let stopped) = result.interruption,
                  case .failed(let failure, evidence: .targetIntact) = stopped.state else {
                return XCTFail("Expected independent intact readback for the second target")
            }
            XCTAssertEqual(stopped.identity, fixture.credentials[1])
            XCTAssertEqual(failure.code, .unavailable)
            XCTAssertEqual(fixture.keychain.deleteCount, 2)
            let storageBeforeReopen = await fixture.itemIDs()
            XCTAssertEqual(storageBeforeReopen, fixture.allItemIDs.subtracting([fixture.credentials[0].resource.key.id]))
            XCTAssertTrue(storageBeforeReopen.contains(fixture.imported.resource.key.id))
            XCTAssertTrue(storageBeforeReopen.contains(fixture.anisette.resource.key.id))
            XCTAssertEqual(fixture.keychain.secretReadCount, 0)

            try await fixture.reopen { recovery in
                let receipts = try await fixture.read(fixture.credentials, on: recovery)
                XCTAssertEqual(receipts.map { $0?.state }, [result.completed[0].state, stopped.state, nil])
            }
            p7AssertRedacted(request, result, stopped, failure, ids: fixture.privateSentinels)
        }
    }

    func testExplicitAnisetteSelectionAndFreshRevisionPerItem() async throws {
        try await withFixture { fixture in
            let targets = [fixture.credentials[0], fixture.anisette]
            let request = try await fixture.request(selection: .signIn(keepAnisetteData: false), targets: targets)
            let result = await fixture.perform(request)
            XCTAssertNil(result.interruption)
            XCTAssertEqual(result.completed.map(\.identity), targets)
            let revisions = result.completed.map(\.storeRevision.value)
            XCTAssertEqual(revisions, [request.expectedRevision.value + 5, request.expectedRevision.value + 10])
            let remaining = await fixture.itemIDs()
            XCTAssertEqual(remaining, fixture.allItemIDs.subtracting(targets.map(\.resource.key.id)))
            let replay = await fixture.perform(request)
            guard case .beforeDispatch(let target, let failure) = replay.interruption else {
                return XCTFail("Expected stale confirmation to stop direct replay")
            }
            XCTAssertEqual(target, targets[0])
            XCTAssertEqual(failure.code, .staleGeneration)
            XCTAssertEqual(fixture.keychain.deleteCount, 2)
        }
    }

    func testDirectServiceSelectionCannotRetireAnImportedOwnerKey() async throws {
        try await withFixture { fixture in
            let request = try await fixture.request(selection: .service, targets: [fixture.imported, fixture.credentials[0]])
            let result = await fixture.perform(request)
            guard case .beforeDispatch(let target, let failure) = result.interruption else {
                return XCTFail("Expected M17 to enforce M06's retained key reference")
            }
            XCTAssertEqual(target, fixture.imported)
            XCTAssertEqual(failure.code, .userRejected)
            XCTAssertTrue(result.completed.isEmpty)
            XCTAssertEqual(fixture.keychain.deleteCount, 0)
            let remaining = await fixture.itemIDs()
            XCTAssertEqual(remaining, fixture.allItemIDs)
            p7AssertRedacted(result, failure, ids: fixture.privateSentinels)
        }
    }

    func testVaultInventoryStillRejectsConflictingForeignBindings() async throws {
        try await withFixture { fixture in
            let partition = fixture.credentials[0].resource.key.partition
            let accountBindings = try fixture.credentials.map { try RecoveryPhysicalResourceIdentity.from($0.resource) }
            guard case .vault(let retainedKey, _) = fixture.imported.resource.reference else {
                return XCTFail("Expected a retained Vault reference")
            }
            let binding = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(retainedKey))
            let matching = try await fixture.vault.recoveryMetadataInventoryPage(
                partition: partition, registeredBindings: accountBindings + [binding], afterAccount: nil, limit: 128
            )
            XCTAssertNil(matching.issue)
            XCTAssertEqual(Set(matching.entries.map(\.resource)), Set(fixture.credentials.map(\.resource)))

            let mismatchedNamespace = try RecoveryPhysicalResourceIdentity(
                family: .signingKeys, storage: .vault, namespaceDigest: String(repeating: "a1", count: 32),
                scope: binding.scope, generations: binding.generations, resourceID: binding.resourceID
            )
            let staleGeneration = try RecoveryPhysicalResourceIdentity(
                family: .signingKeys, storage: .vault, scope: binding.scope,
                generations: ContextGenerations(account: AccountGeneration(rawValue: 3), team: TeamGeneration(rawValue: 4)),
                resourceID: binding.resourceID
            )
            for conflicting in [mismatchedNamespace, staleGeneration] {
                let result = try await fixture.vault.recoveryMetadataInventoryPage(
                    partition: partition, registeredBindings: accountBindings + [conflicting], afterAccount: nil, limit: 128
                )
                XCTAssertEqual(result.issue, .conflicting)
            }
            XCTAssertEqual(fixture.keychain.deleteCount, 0)
        }
    }

    func testUnknownDeleteIsDurableAndNeverRedispatched() async throws {
        try await withFixture(deleteFault: .loseResponse(1)) { fixture in
            let targets = Array(fixture.credentials.prefix(2))
            let request = try await fixture.request(targets: targets)
            let result = await fixture.perform(request)
            guard case .recorded(let receipt) = result.interruption,
                  case .outcomeUnknown(let failure) = receipt.state else {
                return XCTFail("Missing readback alone cannot prove completed deletion")
            }
            XCTAssertEqual(receipt.identity, targets[0])
            XCTAssertEqual(failure.recoveryAction, .reconcileEffect)
            XCTAssertTrue(result.completed.isEmpty)

            try await fixture.reopen { recovery in
                let persisted = try await fixture.read(targets, on: recovery)
                XCTAssertEqual(persisted[0]?.state, receipt.state)
                XCTAssertNil(persisted[1])
                let fresh = try await fixture.request(targets: targets, on: recovery)
                let replay = await fixture.perform(fresh, on: recovery)
                guard case .recorded(let prior) = replay.interruption else {
                    return XCTFail("Expected the original durable outcome")
                }
                XCTAssertEqual(prior.state, receipt.state)
                let view = try await recovery.beginRecovery(
                    ResourceRecoveryRequest(installationID: P7Fixture.installation, deadline: P7Fixture.deadline)
                )
                let reconciled = try await recovery.reconcileCleanup(targets[0], in: view)
                await recovery.endRecovery(view)
                guard case .reconciliationRequired = reconciled.state else {
                    return XCTFail("Unattributed absence must stay unresolved")
                }
                XCTAssertEqual(reconciled.identity, targets[0])
                XCTAssertEqual(fixture.keychain.deleteCount, 1)
            }
        }
    }

    func testStaleProposalAndPersistenceFailureDoNotDispatch() async throws {
        try await withFixture { fixture in
            let request = try await fixture.request(targets: Array(fixture.credentials.prefix(2)))
            let service = KeychainMaintenance(recovery: fixture.recovery, clock: fixture.clock)
            let substituted = await service.perform(request) { _, view in
                try await fixture.proposal(fixture.credentials[1], in: view, on: fixture.recovery)
            }
            guard case .beforeDispatch(let target, let failure) = substituted.interruption else {
                return XCTFail("Expected the substituted target to be rejected")
            }
            XCTAssertEqual(target, fixture.credentials[0])
            XCTAssertEqual(failure.code, .staleGeneration)

            let failedWrite = await service.perform(request) { target, view in
                let proposal = try await fixture.proposal(target, in: view, on: fixture.recovery)
                await fixture.store.armFaultForTesting(.saveFailedBeforeCommit)
                return proposal
            }
            guard case .beforeDispatch(_, let storageFailure) = failedWrite.interruption else {
                return XCTFail("Expected a failed proposal write to stop dispatch")
            }
            XCTAssertEqual(storageFailure.code, .persistenceFailure)
            XCTAssertEqual(fixture.keychain.deleteCount, 0)
            let storedRevision = try await fixture.store.recoveryStoreRevision(schema: fixture.schema)
            XCTAssertEqual(storedRevision, request.expectedRevision)
            let remaining = await fixture.itemIDs()
            XCTAssertEqual(remaining, fixture.allItemIDs)
        }
    }

    func testCancellationAndDeadlineStopBeforeNewEffects() async throws {
        try await withFixture { fixture in
            let request = try await fixture.request(targets: fixture.credentials)
            let service = KeychainMaintenance(recovery: fixture.recovery, clock: fixture.clock)
            let cancelled = await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await service.perform(request) { _, _ in
                    XCTFail("Cancellation must stop before discovery")
                    throw CancellationError()
                }
            }.value
            guard case .beforeDispatch(_, let cancellation) = cancelled.interruption else {
                return XCTFail("Expected cancellation")
            }
            XCTAssertEqual(cancellation.code, .cancelled)

            let expiresDuringDiscovery = await service.perform(request) { target, view in
                let proposal = try await fixture.proposal(target, in: view, on: fixture.recovery)
                fixture.clock.set(P7Fixture.deadline.instant)
                return proposal
            }
            guard case .beforeDispatch(_, let expired) = expiresDuringDiscovery.interruption else {
                return XCTFail("Expected the post-await deadline fence")
            }
            XCTAssertEqual(expired.code, .deadlineExceeded)
            XCTAssertEqual(fixture.keychain.deleteCount, 0)
            let revision = try await fixture.store.recoveryStoreRevision(schema: fixture.schema)
            XCTAssertEqual(revision, request.expectedRevision)
        }
    }

    func testCancellationAfterNativeRemovalPreservesTheWriteAheadReceipt() async throws {
        try await withFixture(deleteFault: .cancelAfter(1)) { fixture in
            let request = try await fixture.request(targets: fixture.credentials)
            let result = await Task { await fixture.perform(request) }.value
            XCTAssertTrue(result.completed.isEmpty)
            guard case .reconciliationRequired(let original, let failure) = result.interruption else {
                return XCTFail("Cancellation before durable settlement must retain the original dispatch")
            }
            XCTAssertEqual(original, fixture.credentials[0])
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(fixture.keychain.deleteCount, 1)
            try await fixture.reopen { recovery in
                let persisted = try await fixture.read(fixture.credentials, on: recovery)
                XCTAssertEqual(persisted.map { $0?.state }, [.executing, nil, nil])
                let view = try await recovery.beginRecovery(
                    ResourceRecoveryRequest(installationID: P7Fixture.installation, deadline: P7Fixture.deadline)
                )
                let uncertain = try await recovery.reconcileCleanup(original, in: view)
                await recovery.endRecovery(view)
                guard case .outcomeUnknown = uncertain.state else {
                    return XCTFail("Reopening must preserve uncertainty without redispatch")
                }
                XCTAssertEqual(uncertain.identity, original)
                XCTAssertEqual(fixture.keychain.deleteCount, 1)
            }
        }
    }

    func testUnqualifiedDispatchRemainsUnavailable() async throws {
        try await withFixture(enableDispatch: false) { fixture in
            let request = try await fixture.request(targets: fixture.credentials)
            let result = await fixture.perform(request)
            guard case .reconciliationRequired(let target, let failure) = result.interruption else {
                return XCTFail("Expected unavailable dispatch with the exact identity for readback")
            }
            XCTAssertEqual(target, fixture.credentials[0])
            XCTAssertEqual(failure.code, .unavailable)
            let stored = try await fixture.read(fixture.credentials, on: fixture.recovery)
            XCTAssertEqual(stored.map { $0?.state }, [.authorized, nil, nil])
            XCTAssertEqual(fixture.keychain.deleteCount, 0)
            let remaining = await fixture.itemIDs()
            XCTAssertEqual(remaining, fixture.allItemIDs)
        }
    }

    private func withFixture(
        deleteFault: P7Keychain.Fault = .none, enableDispatch: Bool = true,
        _ body: (P7Fixture) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTPST0007-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await P7Fixture.open(root: root, fault: deleteFault, enableDispatch: enableDispatch)
        do {
            try await body(fixture)
        } catch {
            try? await fixture.store.close()
            throw error
        }
        try await fixture.store.close()
    }
}

private func p7AssertFailure(_ error: any Error, _ code: FailureCode, line: UInt = #line) {
    XCTAssertEqual((error as? Failure)?.code, code, line: line)
}

private func p7AssertRedacted(_ values: Any..., ids: [String], line: UInt = #line) {
    for value in values {
        for id in ids {
            XCTAssertFalse(String(describing: value).localizedCaseInsensitiveContains(id), line: line)
            XCTAssertFalse(String(reflecting: value).localizedCaseInsensitiveContains(id), line: line)
        }
    }
}

private enum P7FixtureError: Error { case incomplete }

private struct P7Fixture: Sendable {
    static let installation = InstallationID(rawValue: id(44))
    static let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 50))
    static let schemaVersion = PrivateStore.configurationWriterSchemaVersion
    static var digest: SHA256Digest { get throws { try SHA256Digest(bytes: Data(repeating: 0xD6, count: 32)) } }

    let root: URL
    let store: PrivateStore
    let schema: StoreSchema
    let recovery: ResourceRecoveryStore
    let vault: ScopedVault
    let keychain: P7Keychain
    let clock: P7Clock
    let owners: [ProtectedValueOwner: any ResourceOwnerRecoveryPort]
    let registrations: [RecoveryOwnerAuthorityRegistration]
    let credentials: [ResourceCleanupIdentity]
    let anisette: ResourceCleanupIdentity
    let imported: ResourceCleanupIdentity

    var allItemIDs: Set<UUID> { Set((credentials + [anisette, imported]).map(\.resource.key.id)) }
    var privateSentinels: [String] {
        [Self.id(44).uuidString, Self.id(46).uuidString, Self.teamID.rawValue, "P7-private-provider",
         imported.resource.key.id.uuidString, "P7-private-keychain-fixture"]
    }

    static func id(_ value: Int, kind: UInt8 = 0) -> UUID {
        UUID(uuid: (0xCA, 0xFE, 0x00, 0x07, kind, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(value)))
    }

    static func operation(_ value: Int, kind: UInt8 = 1) -> OperationIdentity {
        OperationIdentity(
            operationID: OperationID(rawValue: id(value, kind: kind)),
            attemptID: AttemptID(rawValue: id(value, kind: kind + 1)),
            requestID: RequestID(rawValue: id(value, kind: kind + 2))
        )
    }

    static func accountScope(installation: Int = 44) throws -> Scope {
        try Scope(installationID: InstallationID(rawValue: id(installation)), accountID: AccountID(rawValue: id(46)))
    }

    private static let teamID = AppleTeamID(rawValue: "P7TEAM0047")

    static func teamScope() throws -> Scope {
        try Scope(installationID: installation, accountID: AccountID(rawValue: id(46)), teamID: teamID)
    }

    static func accountGenerations() -> ContextGenerations {
        ContextGenerations(account: AccountGeneration(rawValue: 3))
    }

    static func generations(for scope: Scope) -> ContextGenerations {
        ContextGenerations(account: AccountGeneration(rawValue: 3),
                           team: scope.teamID.map { _ in TeamGeneration(rawValue: 5) })
    }

    static func revision() throws -> StoreRevision {
        try StoreRevision(
            schemaID: StoreSchemaID(rawValue: id(48)), schemaVersion: schemaVersion,
            scope: Scope(installationID: installation), generations: ContextGenerations(), value: 1
        )
    }

    static func target(_ family: RecoveryResourceFamily, scope: Scope, seed: Int) throws -> ResourceCleanupIdentity {
        let (purpose, protection) = try classifications(family)
        let partition = try RecoveryPartition(family: family, scope: scope, storage: .vault)
        let reference = SecretRef(
            id: id(seed, kind: 8), owner: family.owner, purpose: purpose, scope: scope,
            generations: generations(for: scope), protectionClass: protection
        )
        return try ResourceCleanupIdentity(
            resource: RecoveryResource(partition: partition, reference: .vault(reference, namespaceDigest: digest)),
            operation: operation(seed)
        )
    }

    static func classifications(_ family: RecoveryResourceFamily) throws -> (ProtectedValuePurpose, SecretProtectionClass) {
        switch family {
        case .accountCredentials: (.accountCredential, .accountCredential)
        case .anisetteState: (.providerState, .providerState)
        case .signingKeys: (.signingKey, .signingKey)
        default: throw P7FixtureError.incomplete
        }
    }

    static func open(root: URL, fault: P7Keychain.Fault, enableDispatch: Bool) async throws -> Self {
        let account = try accountScope()
        let team = try teamScope()
        let credentialsPartition = try RecoveryPartition(family: .accountCredentials, scope: account, storage: .vault)
        let providerPartition = try RecoveryPartition(family: .anisetteState, scope: account, storage: .vault)
        let signingPartition = try RecoveryPartition(family: .signingKeys, scope: team, storage: .vault)
        let clock = P7Clock()
        let keychain = P7Keychain(fault: fault)
        let access = P7VaultAccess(
            provider: ProviderStateKey(
                installationID: installation, owner: .account(AccountID(rawValue: id(46))),
                providerID: ProviderID(rawValue: "P7-private-provider"), configurationRevision: ProviderConfigurationRevision(rawValue: 2)
            ),
            importedFingerprint: PublicKeyFingerprint(digest: try digest)
        )
        let vault = try ScopedVault(keychain: keychain, clock: clock, inputAccess: access, referenceAuthority: access)
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: id(48)), version: schemaVersion, minimumReadableVersion: 1)
        let store = PrivateStore(rootURL: root, installationID: installation, clock: clock)
        guard case .ready = try await store.open(schema) else { throw P7FixtureError.incomplete }
        let recovery = try ResourceRecoveryStore(store: store, schema: schema, clock: clock, vault: vault)
        if enableDispatch { try await recovery.enableIsolatedCleanupDispatchForValidation() }

        let definitions: [(Int, RecoveryPartition)] = [
            (1, credentialsPartition), (2, credentialsPartition), (3, credentialsPartition),
            (4, providerPartition), (5, signingPartition)
        ]
        var resources: [RecoveryResource] = []
        for (seed, partition) in definitions {
            let scope = partition.scope
            let owner = partition.owner
            let (purpose, protection) = try classifications(partition.family)
            let operation = operation(seed, kind: 10)
            let generations = generations(for: scope)
            let input = SecretInput(
                id: id(seed, kind: 13), issuer: owner, intendedConsumer: owner, purpose: purpose,
                operation: operation, scope: scope, generations: generations, deadline: deadline
            )
            let authorization = try VaultScope(
                owner: owner, operation: operation, scope: scope, generations: generations,
                allowedActions: [.store], allowedPurposes: [purpose], deadline: deadline
            )
            let receipt = try await vault.vault(.store(input, protectionClass: protection), authorization: authorization)
            guard case .stored(let reference) = receipt.outcome else { throw P7FixtureError.incomplete }
            let namespace = try access.expectedNamespaceBinding(for: authorization, reference: reference)
            let namespaceDigest = try namespace.map(ScopedVault.recoveryNamespaceDigest(for:))
                ?? ScopedVault.recoveryNamespaceDigestForUnnamespacedReference()
            resources.append(try RecoveryResource(
                partition: partition, reference: .vault(reference, namespaceDigest: namespaceDigest)
            ))
        }

        // The synthetic imported key uses M06's committed identity binding. Only the
        // credential and provider references enter the unrelated journal history.
        let importedResource = try XCTUnwrap(resources.last)
        try await retainImportedKey(importedResource, in: store)
        let holder = operation(70, kind: 10)
        let holderGenerations = generations(for: team)
        let context = try FrozenContext(
            operationID: holder.operationID, scope: team, configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: holderGenerations, deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 2_000_000_000)),
            interactionPolicy: .foreground
        )
        let plan = try OperationPlan(
            kind: .backup, context: context, requestID: XCTUnwrap(holder.requestID),
            version: OperationPlanVersion(revision: 1, digest: digest), deadline: deadline
        )
        let journal = OperationJournalStore(store: store, schema: schema)
        _ = try await journal.journal(
            .admit(plan: plan, initialSnapshot: OperationSnapshot(plan: plan, attemptID: holder.attemptID)),
            owner: .backups, recovery: JournalRecoveryMetadata(operationResources: .replace(Array(resources.dropLast())))
        )
        let originalOperation = OperationIdentity(operationID: holder.operationID, attemptID: holder.attemptID)
        let holderRevision = try await store.revision(for: team, generations: holderGenerations)
        var owners: [ProtectedValueOwner: any ResourceOwnerRecoveryPort] = [:]
        var registrations: [RecoveryOwnerAuthorityRegistration] = []
        for (offset, partition) in [credentialsPartition, providerPartition, signingPartition].enumerated() {
            let ownerResources = resources.filter { $0.key.partition == partition }
            let references = try ownerResources.map { resource in
                try RecoveryOwnerReference(resource: resource, holder: .backups,
                    source: .staged(originalOperation), committedRevision: holderRevision)
            }
            let owner: any ResourceOwnerRecoveryPort
            let operations: Set<RecoveryOwnerApprovalOperation>
            if partition.owner == .identities {
                owner = IdentitiesRepository(store: store, schema: schema)
                operations = [.holdResolution]
            } else {
                owner = P7Owner(owner: partition.owner, references: references)
                operations = [.cleanup, .holdResolution]
            }
            let registration = try RecoveryOwnerAuthorityRegistration(
                id: id(50 + offset), instanceID: id(60 + offset), owner: partition.owner,
                families: [partition.family], scopes: [partition.scope], partitions: [partition],
                operations: operations, registrationRevision: 1, port: owner
            )
            owners[partition.owner] = owner
            registrations.append(registration)
            try await recovery.registerOwnerAuthority(registration)
        }
        try await recovery.sealOwnerAuthorityCatalog(expectedRegistrationIDs: Set(registrations.map(\.id)))
        for (offset, resource) in resources.dropLast().enumerated() {
            let view = try await recovery.beginRecovery(ResourceRecoveryRequest(installationID: installation, deadline: deadline))
            let query = try RecoveryInventoryQuery(view: view, target: .storage(resource.key.partition))
            let inventory = try await recovery.storageInventory(RecoveryInventoryRequest(query: query))
            guard case .complete = inventory.end else {
                XCTFail("The retained M06 key made \(resource.key.partition.family.rawValue) inventory \(inventory.end)")
                throw P7FixtureError.incomplete
            }
            let hold = try RecoveryHoldResolutionRequest(
                owner: resource.key.partition.owner, resource: resource, subject: .operation(originalOperation),
                expectedStoreRevision: view.revision, resolutionAttemptID: id(offset, kind: 15)
            )
            _ = try await recovery.resolveHold(RecoveryHoldResolutionApproval(request: hold, approvingOwner: hold.owner))
            await recovery.endRecovery(view)
        }
        let targets = try resources.enumerated().map {
            try ResourceCleanupIdentity(resource: $0.element, operation: operation($0.offset + 1))
        }
        return Self(
            root: root, store: store, schema: schema, recovery: recovery, vault: vault,
            keychain: keychain, clock: clock, owners: owners, registrations: registrations,
            credentials: Array(targets.prefix(3)), anisette: targets[3], imported: targets[4]
        )
    }

    private static func retainImportedKey(_ resource: RecoveryResource, in store: PrivateStore) async throws {
        guard case .vault(let reference, _) = resource.reference else { throw P7FixtureError.incomplete }
        let accountTeam = AccountTeamKey(accountID: AccountID(rawValue: id(46)), appleTeamID: teamID)
        let fingerprint = PublicKeyFingerprint(digest: try digest)
        let certificateID = CertificateID(digest: try digest)
        let signingKey = SigningIdentityKey(
            certificateID: certificateID, keyID: KeyID(rawValue: id(81)),
            publicKeyFingerprint: fingerprint, accountTeam: accountTeam
        )
        let metadata = try CertificateMetadata(
            certificateID: certificateID, publicKeyFingerprint: fingerprint,
            subject: CertificateDistinguishedName(rawValue: "CN=P7 synthetic imported identity"),
            issuer: nil, teamClaim: accountTeam, remoteCertificateID: nil,
            validity: CertificateValidity(
                notBefore: Date(timeIntervalSince1970: 1_700_000_000),
                notAfter: Date(timeIntervalSince1970: 1_900_000_000)
            ),
            issuerTrust: .unknown,
            revocation: CertificateRevocationEvidence(status: .unknown, evidenceLevel: nil, observedAt: nil)
        )
        let report = try IdentityReport(
            identityID: IdentityID(rawValue: id(80)), signingKey: signingKey, keyOwner: .team(accountTeam),
            scope: reference.scope, generations: reference.generations, revision: IdentityRevision(rawValue: 1),
            lifecycleStatus: .retainedLocalOnly, keyAvailability: .available, keyCorrespondence: .verified,
            certificate: metadata, profileMembership: IdentityProfileMembership(status: .none, profileIDs: []),
            observedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let binding = try IdentityKeyBindingRecord(identity: report, keyReference: reference)
        let operation = operation(80, kind: 10)
        let plan = try OwnerMutationPlan(
            id: operation.operationID.rawValue, owner: .identities, operation: operation, scope: reference.scope,
            generations: reference.generations, deadline: deadline, mutations: [.upsert(.identityKeyBinding(binding))]
        )
        let revision = try await store.revision(for: reference.scope, generations: reference.generations)
        _ = try await store.commit(.ownerChanges(plan), expectedRevision: revision)
    }

    func request(
        selection: KeychainMaintenance.Selection = .signIn(keepAnisetteData: true),
        targets: [ResourceCleanupIdentity], on reopened: ResourceRecoveryStore? = nil
    ) async throws -> KeychainMaintenance.Request {
        let recovery = reopened ?? self.recovery
        let view = try await recovery.beginRecovery(ResourceRecoveryRequest(installationID: Self.installation, deadline: Self.deadline))
        await recovery.endRecovery(view)
        return try KeychainMaintenance.Request(selection: selection, targets: targets, expectedRevision: view.revision, deadline: Self.deadline)
    }

    func perform(_ request: KeychainMaintenance.Request, on reopened: ResourceRecoveryStore? = nil) async
        -> KeychainMaintenance.Result {
        let recovery = reopened ?? self.recovery
        return await KeychainMaintenance(recovery: recovery, clock: clock).perform(request) { target, view in
            try await proposal(target, in: view, on: recovery)
        }
    }

    func proposal(
        _ target: ResourceCleanupIdentity, in view: ResourceRecoveryView, on recovery: ResourceRecoveryStore
    ) async throws -> ResourceCleanupProposal {
        let partition = target.resource.key.partition
        let owner = try XCTUnwrap(owners[partition.owner])
        func query(_ target: RecoveryInventoryTarget) throws -> RecoveryInventoryRequest {
            try RecoveryInventoryRequest(query: RecoveryInventoryQuery(view: view, target: target))
        }
        let partitions = try await recovery.partitions(query(.partitions))
        let ownerPage = try await owner.inventory(query(.owner(partition)))
        let journal = try await recovery.journalInventory(query(.journal(partition)))
        let outbox = try await recovery.outboxEntries(query(.outbox(partition)))
        let storage = try await recovery.storageInventory(query(.storage(partition)))
        let candidate = try XCTUnwrap(storage.entries.first { $0.resource == target.resource })
        let ends = [partitions.end, ownerPage.end, journal.end, outbox.end, storage.end]
        let attestations = try ends.map { end in
            guard case .complete(let attestation) = end else { throw P7FixtureError.incomplete }
            return attestation
        }
        return try ResourceCleanupProposal(identity: target, view: view, candidate: candidate, attestations: Set(attestations))
    }

    func read(_ identities: [ResourceCleanupIdentity], on recovery: ResourceRecoveryStore) async throws
        -> [ResourceCleanupReceipt?] {
        let view = try await recovery.beginRecovery(ResourceRecoveryRequest(installationID: Self.installation, deadline: Self.deadline))
        do {
            var receipts: [ResourceCleanupReceipt?] = []
            for identity in identities { receipts.append(try await recovery.readCleanup(identity, in: view)) }
            await recovery.endRecovery(view)
            return receipts
        } catch {
            await recovery.endRecovery(view)
            throw error
        }
    }

    func reopen(_ body: (ResourceRecoveryStore) async throws -> Void) async throws {
        try await store.close()
        let reopened = PrivateStore(rootURL: root, installationID: Self.installation, clock: clock)
        guard case .ready = try await reopened.open(schema) else { throw P7FixtureError.incomplete }
        do {
            let recovery = try ResourceRecoveryStore(store: reopened, schema: schema, clock: clock, vault: vault)
            for registration in registrations {
                if registration.owner == .identities {
                    try await recovery.registerOwnerAuthority(RecoveryOwnerAuthorityRegistration(
                        id: registration.id, instanceID: registration.instanceID, owner: registration.owner,
                        families: registration.families, scopes: registration.scopes, partitions: registration.partitions,
                        operations: registration.operations, registrationRevision: registration.registrationRevision,
                        port: IdentitiesRepository(store: reopened, schema: schema)
                    ))
                } else {
                    try await recovery.registerOwnerAuthority(registration)
                }
            }
            try await recovery.sealOwnerAuthorityCatalog(expectedRegistrationIDs: Set(registrations.map(\.id)))
            try await body(recovery)
        } catch {
            try? await reopened.close()
            throw error
        }
        try await reopened.close()
    }

    func itemIDs() async -> Set<UUID> {
        var ids = Set<UUID>()
        let targets = credentials + [anisette, imported]
        let bindings = targets.compactMap { try? RecoveryPhysicalResourceIdentity.from($0.resource) }
        for partition in Set(targets.map(\.resource.key.partition)) {
            let page = try? await vault.recoveryMetadataInventoryPage(
                partition: partition, registeredBindings: bindings, afterAccount: nil, limit: 128
            )
            ids.formUnion(page?.entries.map(\.resource.key.id) ?? [])
        }
        return ids
    }
}

private actor P7Owner: ResourceOwnerRecoveryPort {
    nonisolated let owner: ProtectedValueOwner
    private var references: [RecoveryOwnerReference]
    private var retired = Set<RecoveryResource>()
    private var revision: UInt64 = 1

    init(owner: ProtectedValueOwner, references: [RecoveryOwnerReference]) {
        self.owner = owner
        self.references = references
    }

    func inventory(_ request: RecoveryInventoryRequest) throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        let ordered = try references.map { (try RecoveryOwnerInventoryOrdering.fingerprint($0), $0) }
            .sorted { $0.0 < $1.0 }.map(\.1)
        let attestation = RecoveryInventoryAttestation(
            id: UUID(), query: request.query, inventoryRevision: revision, scannedCount: UInt64(ordered.count)
        )
        return try RecoveryInventoryPage(request: request, entries: ordered, end: .complete(attestation))
    }

    func approveCleanup(
        _ proposal: ResourceCleanupProposal, proposed: ResourceCleanupReceipt, deadline: MonotonicDeadline
    ) throws -> ResourceCleanupOwnerApprovalResult {
        guard owner != .identities, retired.contains(proposal.identity.resource) else { return .declined }
        return .approved(try ResourceCleanupOwnerApproval(
            approvalID: proposal.identity.operation.attemptID.rawValue, proposal: proposal, proposedReceipt: proposed,
            ownerAuthorityRevision: 1, evidenceDigest: P7Fixture.digest.hex,
            deadline: deadline, issuedAt: MonotonicInstant(uptimeNanoseconds: 1)
        ))
    }

    func revokeCleanup(_ expected: ResourceCleanupReceipt) throws -> ResourceCleanupReceipt {
        throw P7FixtureError.incomplete
    }

    func authorizeHoldResolution(_ request: RecoveryHoldResolutionRequest) throws -> RecoveryHoldResolutionApproval {
        guard owner != .identities, references.contains(where: { $0.resource == request.resource }) else {
            throw P7FixtureError.incomplete
        }
        references.removeAll { $0.resource == request.resource }
        retired.insert(request.resource)
        revision += 1
        return try RecoveryHoldResolutionApproval(request: request, approvingOwner: owner)
    }
}

private struct P7VaultAccess: VaultSecretInputAccess, VaultReferenceAuthority {
    let provider: ProviderStateKey
    let importedFingerprint: PublicKeyFingerprint

    private func namespace(for purpose: ProtectedValuePurpose) -> VaultNamespaceBinding? {
        switch purpose {
        case .providerState: .provider(provider)
        case .signingKey: .signingKeyFingerprint(importedFingerprint)
        default: nil
        }
    }

    func withSecretInput(
        _ input: SecretInput, authorization: VaultScope, at now: MonotonicInstant,
        using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void
    ) throws {
        try Data("P7-private-keychain-fixture".utf8).withUnsafeBytes {
            try body($0, VaultInputBinding(issuer: input.issuer, namespace: namespace(for: input.purpose)))
        }
    }

    func expectedNamespaceBinding(for authorization: VaultScope, reference: SecretRef) throws -> VaultNamespaceBinding? {
        namespace(for: reference.purpose)
    }
}

private final class P7Clock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 1)
    func now() -> MonotonicInstant { lock.withLock { instant } }
    func set(_ value: MonotonicInstant) { lock.withLock { instant = value } }
}

private final class P7Keychain: ScopedVaultKeychainClient, @unchecked Sendable {
    enum Fault: Equatable, Sendable {
        case none
        case retain(Int)
        case loseResponse(Int)
        case cancelAfter(Int)
    }

    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "com.example.bystore.pst0007")
    private let lock = NSLock()
    private let fault: Fault
    private var entries: [String: ScopedVaultKeychainRecord] = [:]
    private var revision: UInt64 = 1
    private var deletes = 0
    private var secretReads = 0

    init(fault: Fault) { self.fault = fault }
    var deleteCount: Int { lock.withLock { deletes } }
    var secretReadCount: Int { lock.withLock { secretReads } }

    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        lock.withLock {
            guard entries[account] == nil else { return .status(errSecDuplicateItem) }
            entries[account] = ScopedVaultKeychainRecord(
                metadata: metadata, secret: Data(secret), attributes: ScopedVaultKeychainAttributes(
                    itemClass: kSecClassGenericPassword as String, serviceIdentifier: policy.serviceIdentifier,
                    account: account, accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
                    synchronizable: false, accessGroup: nil
                )
            )
            revision += 1
            return .status(errSecSuccess)
        }
    }

    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        lock.withLock {
            if includeSecret { secretReads += 1 }
            guard let item = entries[account] else { return .failure(errSecItemNotFound) }
            return .success(ScopedVaultKeychainRecord(
                metadata: item.metadata, secret: includeSecret ? item.secret : nil, attributes: item.attributes
            ))
        }
    }

    func delete(account: String) -> OSStatus {
        lock.withLock {
            deletes += 1
            if fault == .retain(deletes) { return errSecIO }
            guard entries.removeValue(forKey: account) != nil else { return errSecItemNotFound }
            revision += 1
            if fault == .cancelAfter(deletes) { withUnsafeCurrentTask { $0?.cancel() } }
            return fault == .loseResponse(deletes) ? errSecIO : errSecSuccess
        }
    }

    func inventoryMetadata(afterAccount: String?, limit: Int) -> ScopedVaultKeychainInventoryResult {
        lock.withLock {
            let remaining = entries.keys.sorted().filter { key in afterAccount.map { key > $0 } ?? true }
            let items = remaining.prefix(limit).compactMap { key in
                entries[key].map { ScopedVaultKeychainInventoryItem(metadata: $0.metadata, attributes: $0.attributes) }
            }
            return .page(items: items, revision: revision,
                         nextAccount: remaining.count > items.count ? items.last?.attributes.account : nil)
        }
    }
}
