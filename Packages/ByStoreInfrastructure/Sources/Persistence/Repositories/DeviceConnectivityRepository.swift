import Foundation
import ByStoreDomain

struct DeviceOwnerRow: Sendable {
    let record: OwnerStoreRecord
    let scopeRevision: StoreRevision
    let revision: UInt64
    let operation: OperationIdentity
    let keyDigest: String
    let payloadDigest: String

    var pairing: PairingRecordRef? {
        if case .pairing(let record) = record { return record }
        return nil
    }
}

struct DevicePairingRetirement: Codable, Hashable, Sendable, CustomDebugStringConvertible {
    let key: PairingRecordIdentity
    let protocolName: String
    let pairingRevision: UInt64
    let rowRevision: UInt64
    let originalOperation: OperationIdentity
    let authorizationID: UUID
    let resource: RecoveryPhysicalResourceIdentity

    var debugDescription: String { "DevicePairingRetirement(<redacted>)" }
}

struct DeviceOwnerHistory: Sendable {
    var deviceGeneration: UInt64 = 0
    var pairingGeneration: UInt64 = 0
    var forgotten = false
    var retirements: [DevicePairingRetirement] = []
}

struct DeviceOwnerSnapshot: Sendable, CustomDebugStringConvertible {
    let storeRevision: StoreRevision
    let writeRevision: StoreRevision
    let rows: [DeviceOwnerRow]
    let bindings: [RecoveryBindingPayload]
    let history: DeviceOwnerHistory
    let lineageDigest: String

    var device: DeviceOwnerRow? {
        rows.first {
            if case .device = $0.record { return true }
            return false
        }
    }

    var debugDescription: String { "DeviceOwnerSnapshot(<redacted>)" }
}

struct DeviceGenerationAdmission: Codable, Hashable, Sendable, CustomDebugStringConvertible {
    enum Kind: String, Codable, Hashable, Sendable {
        case stagePairing, select, retirePairing, forget
    }

    let kind: Kind
    let scope: Scope
    let generations: ContextGenerations
    let targetDigest: String
    let sourceDigest: String?
    let commitDigest: String
    let verifiedPeerDigest: String?
    let activatedPairing: PairingRecordIdentity?
    let retirement: DevicePairingRetirement?

    var debugDescription: String { "DeviceGenerationAdmission(<redacted>)" }

    func fits(_ intent: ConfigurationGenerationIntent) -> Bool {
        guard intent.registration.owner == .devices,
              intent.writerVersion >= PrivateStore.deviceLifecycleWriterSchemaVersion,
              scope.isDeviceOwnerScope(installation: intent.previous.scope.installationID),
              generations.isDeviceOwnerGeneration,
              PrivatePersistenceKey.isFingerprint(targetDigest),
              sourceDigest.map(PrivatePersistenceKey.isFingerprint) ?? true,
              PrivatePersistenceKey.isFingerprint(commitDigest),
              (intent.previous.scope.deviceID != nil) == (sourceDigest != nil) else { return false }

        if kind == .select {
            return retirement == nil && activatedPairing != nil
                && intent.proposed.scope == scope && intent.proposed.generations == generations
                && verifiedPeerDigest.map(PrivatePersistenceKey.isFingerprint) == true
        }
        guard verifiedPeerDigest == nil, activatedPairing == nil else { return false }
        if kind == .retirePairing {
            guard let retirement, PairingProtocol(rawValue: retirement.protocolName) != nil,
                  retirement.pairingRevision > 0, retirement.rowRevision > 0,
                  retirement.resource.family == .pairingState, retirement.resource.storage == .vault,
                  retirement.resource.scope == scope, retirement.resource.generations == generations,
                  retirement.resource.namespaceDigest != nil else { return false }
        } else if retirement != nil {
            return false
        }
        if kind == .stagePairing || intent.previous.scope != scope {
            return intent.proposed == intent.previous
        }
        return (kind == .retirePairing && intent.proposed == intent.previous)
            || (intent.proposed.scope.deviceID == nil && intent.proposed.generations == ContextGenerations())
    }
}

extension Scope {
    func isDeviceOwnerScope(installation: InstallationID) -> Bool {
        installationID == installation && deviceID != nil && accountID == nil
            && teamID == nil && appID == nil && sourceID == nil
    }
}

extension ContextGenerations {
    var isDeviceOwnerGeneration: Bool {
        device != nil && pairing != nil && account == nil && team == nil && session == nil
    }
}

extension PairingRecordRef {
    func recoveryIdentity() throws -> RecoveryPhysicalResourceIdentity {
        let namespace = try ScopedVault.recoveryNamespaceDigest(for: .pairing(identity: identity, protocolKind: peer.protocolKind))
        return try RecoveryPhysicalResourceIdentity(
            family: .pairingState, storage: .vault, namespaceDigest: namespace.hex,
            scope: scope, generations: generations, resourceID: credential.id
        )
    }
}

/// The original M10 session adapter supplies a current, independently verified peer and
/// drains the exact retiring scope. The repository never opens a native session itself.
protocol DeviceRepositoryAuthority: Sendable {
    func verifiedPeer(for record: PairingRecordRef, storedIdentity: DeviceIdentitySnapshot?,
                      context: DeviceRequestContext) async throws -> DeviceIdentitySnapshot
    func drain(scope: Scope, generations: ContextGenerations, context: DeviceRequestContext) async throws
    func authorizeRetirement(_ record: PairingRecordRef, authorization: DeleteAuthorization) async throws
    func authorizeForget(_ revision: StoreRevision, context: DeviceRequestContext) async throws
}

protocol DevicePairingMetadataReading: Sendable {
    func recoveryMetadataInventoryPage(
        partition: RecoveryPartition, registeredBindings: [RecoveryPhysicalResourceIdentity],
        afterAccount: String?, limit: Int
    ) async throws -> ScopedVaultRecoveryMetadataPage
}

extension ScopedVault: DevicePairingMetadataReading {}

extension DeviceConnectivityRepository {
    enum Change: Sendable {
        case stage(PairingRecordRef)
        case select(PairingRecordRef)
        case retire(PairingRecordIdentity, DeleteAuthorization)
        case forget
    }
}

actor DeviceConnectivityRepository: ResourceOwnerRecoveryPort {
    nonisolated let owner: ProtectedValueOwner = .pairing
    private let store: PrivateStore
    private let schema: StoreSchema
    private let installation: InstallationID
    private let vault: any DevicePairingMetadataReading
    private let authority: any DeviceRepositoryAuthority
    private let clock: any MonotonicClock
    private let registration: ConfigurationGenerationRegistration
    private var registrationToken: UUID?
    private var writing = false

    private struct Cursor {
        let value: RecoveryInventoryCursor
        let observation: String
    }

    private struct Attestation {
        let value: RecoveryInventoryAttestation
        let observation: String
    }

    private var cursors: [UUID: Cursor] = [:]
    private var attestations: [RecoveryInventoryQuery: Attestation] = [:]

    init(
        store: PrivateStore, schema: StoreSchema, installation: InstallationID, vault: any DevicePairingMetadataReading,
        authority: any DeviceRepositoryAuthority, authorityID: UUID, clock: any MonotonicClock
    ) {
        self.store = store
        self.schema = schema
        self.installation = installation
        self.vault = vault
        self.authority = authority
        self.clock = clock
        registration = ConfigurationGenerationRegistration(owner: .devices, authorityID: authorityID, instanceID: UUID())
    }

    /// The selection is durable metadata. A caller must revalidate the peer before
    /// using a restored record or acquiring any device/backend lease.
    func restoredSelection() async throws -> ConfigurationGenerationOwnerState? {
        let checkpoint = try await store.configurationGenerationCheckpoint()
        guard checkpoint.state.pending == nil else { throw failure(.unavailable) }
        guard let receipt = checkpoint.committedReceipts.first(where: { $0.intent.registration.owner == .devices }) else {
            return nil
        }
        guard receipt.intent.registration.authorityID == registration.authorityID,
              receipt.intent.proposed.scope.installationID == installation else { throw failure(.userRejected) }
        guard receipt.intent.proposed.scope.deviceID != nil else { return nil }
        return receipt.intent.proposed
    }

    func read(scope: Scope, generations: ContextGenerations) async throws -> DeviceOwnerSnapshot {
        try await store.deviceOwnerSnapshot(scope: scope, generations: generations, schema: schema)
    }

    func commit(
        _ change: Change, context: DeviceRequestContext, expected: StoreRevision,
        expectedSelectionRevision: UInt64
    ) async throws -> ConfigurationGenerationReceipt {
        try check(context)
        guard schema.version >= PrivateStore.deviceLifecycleWriterSchemaVersion, !writing else {
            throw failure(.unavailable, context)
        }
        writing = true
        defer { writing = false }

        let checkpoint = try await store.configurationGenerationCheckpoint()
        guard checkpoint.state.pending == nil else { throw failure(.unavailable, context) }
        let previous = try currentSelection(checkpoint)
        guard previous.ownerRevision == expectedSelectionRevision else { throw failure(.staleGeneration, context) }
        let target = try await store.deviceOwnerSnapshot(
            scope: context.scope, generations: context.generations, schema: schema, expectedStoreRevision: checkpoint.storeRevision
        )
        guard target.writeRevision == expected, !target.history.forgotten else {
            throw failure(.staleGeneration, context)
        }
        let source = try await readSelection(previous, revision: checkpoint.storeRevision)
        try check(context)
        let selectedPairing = checkpoint.committedReceipts.first {
            $0.intent.registration.owner == .devices
        }?.intent.deviceLifecycle?.activatedPairing

        var next = previous
        var verification: String?
        var activatedPairing: PairingRecordIdentity?
        var retirement: DevicePairingRetirement?
        let kind: DeviceGenerationAdmission.Kind
        let changes: [OwnerStoreMutation]
        switch change {
        case .stage(let candidate):
            try candidate.validate(expectedDevice: candidate.peer.deviceID,
                currentScope: context.scope, currentGenerations: context.generations)
            guard candidate.status == .unverified else { throw failure(.userRejected, context) }
            _ = try await protectedEntry(candidate, target: target, deadline: context.deadline, acceptingUnbound: true)
            kind = .stagePairing
            changes = [.upsert(.pairing(candidate))]
        case .select(let candidate):
            try candidate.validate(expectedDevice: candidate.peer.deviceID,
                currentScope: context.scope, currentGenerations: context.generations)
            try checkSelectionLineage(candidate, target: target, previous: previous,
                                       selectedPairing: selectedPairing, context: context)
            let known = target.rows.first { $0.pairing == candidate }
            guard known != nil || candidate.status == .unverified else { throw failure(.userRejected, context) }
            _ = try await protectedEntry(candidate, target: target, deadline: context.deadline)
            let stored: DeviceIdentitySnapshot?
            if case .device(let identity)? = target.device?.record { stored = identity } else { stored = nil }
            if previous.scope.deviceID != nil {
                try await askAuthority(context) {
                    try await authority.drain(scope: previous.scope, generations: previous.generations, context: context)
                }
            }
            let identity = try await askAuthority(context) {
                try await authority.verifiedPeer(for: candidate, storedIdentity: stored, context: context)
            }
            guard identity.peer == candidate.peer else { throw failure(.staleGeneration, context) }
            _ = try await protectedEntry(candidate, target: target, deadline: context.deadline)
            next = try successor(previous, scope: context.scope, generations: context.generations)
            let active = try PairingRecordRef(
                identity: candidate.identity, peer: candidate.peer, revision: candidate.revision,
                formatVersion: candidate.formatVersion, credential: candidate.credential, scope: candidate.scope,
                generations: candidate.generations, status: .authenticated
            )
            verification = try PrivateStore.deviceRecordDigest(identity)
            activatedPairing = candidate.identity
            kind = .select
            changes = [.upsert(.device(identity)), .upsert(.pairing(active))]
        case .retire(let key, let authorization):
            guard let row = target.rows.first(where: { $0.pairing?.identity == key }),
                  let pair = row.pairing, pair.generations == context.generations else {
                throw failure(.staleGeneration, context)
            }
            try authorization.validate(target: .pairing(key, expectedRevision: pair.revision), currentRevision: pair.revision,
                                        owner: .pairing, operation: context.operation, scope: context.scope,
                                        generations: context.generations, at: clock.now())
            try await askAuthority(context) {
                try await authority.authorizeRetirement(pair, authorization: authorization)
            }
            try await askAuthority(context) {
                try await authority.drain(scope: context.scope, generations: context.generations, context: context)
            }
            let entry = try await protectedEntry(pair, target: target, deadline: context.deadline)
            guard entry.lease == .unleased else { throw failure(.conflictingIdentity, context) }
            retirement = try DevicePairingRetirement(key: key, protocolName: pair.peer.protocolKind.rawValue,
                pairingRevision: pair.revision, rowRevision: row.revision, originalOperation: row.operation,
                authorizationID: authorization.id, resource: pair.recoveryIdentity())
            if previous.scope == context.scope, previous.generations == context.generations,
               selectedPairing == key || (selectedPairing == nil && pair.status == .authenticated) {
                next = try successor(previous, scope: Scope(installationID: installation), generations: ContextGenerations())
            }
            kind = .retirePairing
            changes = [.remove(.pairing(key), expectedRecordRevision: row.revision)]
        case .forget:
            guard let device = target.device, device.scopeRevision.generations == context.generations,
                  target.rows.allSatisfy({ $0.pairing == nil }) else {
                throw failure(.conflictingIdentity, context)
            }
            try await askAuthority(context) {
                try await authority.authorizeForget(expected, context: context)
            }
            try await askAuthority(context) {
                try await authority.drain(scope: context.scope, generations: context.generations, context: context)
            }
            if previous.scope == context.scope {
                next = try successor(previous, scope: Scope(installationID: installation), generations: ContextGenerations())
            }
            kind = .forget
            changes = [.remove(device.record.key, expectedRecordRevision: device.revision)]
        }

        try check(context)
        let plan = try OwnerMutationPlan(id: UUID(), owner: .devices, operation: context.operation,
            scope: context.scope, generations: context.generations, deadline: context.deadline, mutations: changes)
        let batch = OwnerMutationBatch.ownerChanges(plan)
        let digest = try PrivateStore.deviceCommitDigest(batch, expected: expected, schema: schema)
        let admission = DeviceGenerationAdmission(kind: kind, scope: context.scope, generations: context.generations,
            targetDigest: target.lineageDigest, sourceDigest: source?.lineageDigest, commitDigest: digest,
            verifiedPeerDigest: verification, activatedPairing: activatedPairing, retirement: retirement)
        let intent = ConfigurationGenerationIntent(schemaID: schema.id.rawValue, writerVersion: schema.version,
            registration: registration, operation: context.operation, previous: previous, proposed: next,
            expectedStoreRevision: checkpoint.storeRevision.value, expectedAdmissionRevision: checkpoint.state.admissionRevision,
            deviceLifecycle: admission)
        let token = try await register()
        let prepared = try await store.beginConfigurationGenerationTransition(intent, registrationToken: token, deadline: context.deadline)
        do {
            let dispatch = try await store.dispatchConfigurationGenerationTransition(prepared)
            let commit = try await store.commitConfigurationGenerationOwner(batch, expectedRevision: expected, dispatch: dispatch)
            guard commit.certainty == .confirmed else {
                try? await store.markConfigurationGenerationUnknown(intent, registrationToken: token)
                throw failure(.unknownOutcome, context)
            }
        } catch {
            // Only the writer's exact local witness can settle a known-unstarted attempt.
            // Unknown replies are left for explicit reconciliation.
            if let error = error as? Failure, error.code != .unknownOutcome {
                _ = try? await settle(intent, token: token)
            }
            throw error
        }
        return try await settle(intent, token: token)
    }

    func reconcile(_ operation: OperationIdentity) async throws -> ConfigurationGenerationReceipt {
        guard !writing else { throw failure(.unavailable) }
        writing = true
        defer { writing = false }
        let checkpoint = try await store.configurationGenerationCheckpoint()
        let pending = checkpoint.state.pending?.intent
        let intent = if pending?.operation == operation { pending }
            else { try await store.deviceGenerationReceipt(operation)?.intent }
        guard let intent, intent.registration.authorityID == registration.authorityID else { throw failure(.unavailable) }
        return try await store.reconcileConfigurationGenerationTransition(intent, registrationToken: register())
    }

    func applicationRegistration() -> ApplicationGenerationOwnerRegistration {
        ApplicationGenerationOwnerRegistration(authority: DeviceGenerationAuthority(store: store, registration: registration))
    }

    private func register() async throws -> UUID {
        if let registrationToken { return registrationToken }
        let token = try await store.registerConfigurationGenerationAuthority(applicationRegistration().authority)
        registrationToken = token
        return token
    }

    private func settle(_ intent: ConfigurationGenerationIntent, token: UUID) async throws -> ConfigurationGenerationReceipt {
        try await Task.detached { [store] in
            try await store.reconcileConfigurationGenerationTransition(intent, registrationToken: token)
        }.value
    }

    private func currentSelection(_ checkpoint: ConfigurationGenerationCheckpoint) throws -> ConfigurationGenerationOwnerState {
        if let last = checkpoint.committedReceipts.first(where: { $0.intent.registration.owner == .devices }) {
            guard last.intent.registration.authorityID == registration.authorityID else { throw failure(.userRejected) }
            return last.intent.proposed
        }
        return try ConfigurationGenerationOwnerState(scope: Scope(installationID: installation),
            generations: ContextGenerations(), ownerRevision: 0)
    }

    private func readSelection(_ state: ConfigurationGenerationOwnerState, revision: StoreRevision) async throws -> DeviceOwnerSnapshot? {
        guard state.scope.deviceID != nil else { return nil }
        return try await store.deviceOwnerSnapshot(scope: state.scope, generations: state.generations,
                                                  schema: schema, expectedStoreRevision: revision)
    }

    private func successor(_ prior: ConfigurationGenerationOwnerState, scope: Scope,
                           generations: ContextGenerations) throws -> ConfigurationGenerationOwnerState {
        let (revision, overflow) = prior.ownerRevision.addingReportingOverflow(1)
        guard !overflow else { throw failure(.invariantViolation) }
        return ConfigurationGenerationOwnerState(scope: scope, generations: generations, ownerRevision: revision)
    }

    private func check(_ context: DeviceRequestContext) throws {
        guard context.scope.isDeviceOwnerScope(installation: installation), context.generations.isDeviceOwnerGeneration else {
            throw failure(.invalidInput, context)
        }
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
    }

    private func checkSelectionLineage(
        _ pair: PairingRecordRef, target: DeviceOwnerSnapshot, previous: ConfigurationGenerationOwnerState,
        selectedPairing: PairingRecordIdentity?, context: DeviceRequestContext
    ) throws {
        let prior = target.device?.scopeRevision.generations
        let device = context.generations.device?.rawValue ?? 0
        let pairing = context.generations.pairing?.rawValue ?? 0
        let deviceMark = max(target.history.deviceGeneration, prior?.device?.rawValue ?? 0)
        let pairingMark = max(target.history.pairingGeneration, prior?.pairing?.rawValue ?? 0)
        let returning = previous.scope != context.scope && deviceMark > 0
        let replacing = previous.scope == context.scope && selectedPairing != pair.identity
        // Avoid verifying or draining live state for an already stale candidate.
        // M17 repeats this check inside the writer transaction.
        guard device >= deviceMark, pairing >= pairingMark, !returning || device > deviceMark,
              !replacing || pairing > (previous.generations.pairing?.rawValue ?? 0) else {
            throw failure(.staleGeneration, context)
        }
    }

    private func askAuthority<Value: Sendable>(
        _ context: DeviceRequestContext, _ body: () async throws -> Value
    ) async throws -> Value {
        try check(context)
        do {
            let result = try await body()
            try check(context)
            return result
        } catch let error as Failure {
            throw error
        } catch is CancellationError {
            throw failure(.cancelled, context)
        } catch {
            throw failure(.unavailable, context)
        }
    }

    private func failure(_ code: FailureCode, _ context: DeviceRequestContext? = nil, scope: Scope? = nil) -> Failure {
        Failure(classification: FailureClassification(domain: code == .cancelled ? .cancellation : .persistence,
            code: code, phase: .committing,
            retry: code == .unknownOutcome ? .afterReconciliation : .never,
            effectCertainty: code == .unknownOutcome ? .unknown : code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: code == .unknownOutcome ? .reconcileEffect : .none),
            operationID: context?.operation.operationID, attemptID: context?.operation.attemptID,
            scope: context?.scope ?? scope)
    }
}

private struct DeviceGenerationAuthority: ConfigurationGenerationOwnerAuthority {
    let store: PrivateStore
    let registration: ConfigurationGenerationRegistration

    func readback(of intent: ConfigurationGenerationIntent) async throws -> ConfigurationGenerationReadback {
        guard intent.registration.authorityID == registration.authorityID else { return .unavailable }
        return try await store.deviceGenerationReadback(intent)
    }
}

extension DeviceConnectivityRepository {
    func inventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        guard case .owner(let partition) = request.query.target, partition.family == .pairingState,
              partition.storage == .vault, partition.scope.isDeviceOwnerScope(installation: installation),
              schema.version >= PrivateStore.deviceLifecycleWriterSchemaVersion else {
            return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unsupportedFamily))
        }
        let view = request.query.view
        let now = clock.now()
        try view.validate(at: now)
        cursors = cursors.filter { !$0.value.value.query.view.deadline.isExpired(at: now) }
        attestations = attestations.filter { !$0.key.view.deadline.isExpired(at: now) }
        if let prior = request.after, cursors[prior.id]?.value != prior {
            throw failure(.staleGeneration, scope: partition.scope)
        }
        let snapshot = try await store.deviceOwnerSnapshot(scope: partition.scope, generations: nil,
                                                          schema: schema, expectedStoreRevision: view.revision)
        let physical = try await vaultEntries(partition: partition, target: snapshot, deadline: view.deadline)
        let checkpoint = try await store.configurationGenerationCheckpoint()
        guard checkpoint.storeRevision == view.revision else { throw failure(.staleGeneration, scope: partition.scope) }
        try view.validate(at: clock.now())
        let state = try currentSelection(checkpoint)

        var issue = physical.issue
        var entries: [(String, RecoveryOwnerReference)] = []
        let byKey = Dictionary(grouping: physical.entries, by: { $0.resource.key.id })
        for row in snapshot.rows {
            guard let pairing = row.pairing else { continue }
            let identity = try pairing.recoveryIdentity()
            let proofs = snapshot.bindings.filter { matches($0, row, physical: identity) }
            guard proofs.count == 1, let binding = proofs.first,
                  let observed = byKey[identity.resourceID], observed.count == 1, let entry = observed.first,
                  try RecoveryPhysicalResourceIdentity.from(entry.resource) == identity else {
                issue = issue ?? .unknownOwner
                continue
            }
            let selection = checkpoint.committedReceipts.first { $0.intent.registration.owner == .devices }
            let isSelected = state.scope == pairing.scope && state.generations == pairing.generations
                && checkpoint.state.pending == nil && pairing.status == .authenticated
                && selection?.intent.deviceLifecycle?.activatedPairing == pairing.identity
            let reference = try RecoveryOwnerReference(resource: entry.resource, holder: .devices,
                source: isSelected ? .committed(.pairing(pairing.identity)) : .retained(.pairing(pairing.identity)),
                committedRevision: StoreRevision(schemaID: schema.id, schemaVersion: schema.version,
                    scope: pairing.scope, generations: pairing.generations, value: binding.sourceRevision))
            entries.append((try RecoveryOwnerInventoryOrdering.fingerprint(reference), reference))
        }
        if checkpoint.state.pending != nil { issue = issue ?? .unavailable }

        entries.sort(by: { $0.0 < $1.0 })
        let witness = PrivatePersistenceKey.fingerprint(Data(
            (entries.map(\.0) + [snapshot.lineageDigest, physical.epoch, issue?.rawValue ?? "complete"])
                .joined(separator: "\n").utf8
        ))
        return try page(request, entries: entries.map(\.1), observation: witness, issue: issue)
    }

    /// Retiring a pairing record never directly deletes vault bytes. The cleanup
    /// coordinator retains its independent inventory, approval and dispatch policy.
    func approveCleanup(
        _ proposal: ResourceCleanupProposal, proposed: ResourceCleanupReceipt, deadline: MonotonicDeadline
    ) async throws -> ResourceCleanupOwnerApprovalResult {
        .declined
    }

    func revokeCleanup(_ expected: ResourceCleanupReceipt) async throws -> ResourceCleanupReceipt {
        throw failure(.unavailable, scope: expected.identity.resource.key.partition.scope)
    }

    func authorizeHoldResolution(_ request: RecoveryHoldResolutionRequest) async throws -> RecoveryHoldResolutionApproval {
        let partition = request.resource.key.partition
        guard request.owner == .pairing, partition.family == .pairingState, partition.storage == .vault,
              case .operation(let original) = request.subject,
              partition.scope.isDeviceOwnerScope(installation: installation) else {
            throw failure(.userRejected, scope: partition.scope)
        }
        let identity = try RecoveryPhysicalResourceIdentity.from(request.resource)
        let snapshot = try await store.deviceOwnerSnapshot(scope: partition.scope, generations: nil, schema: schema,
                                                          expectedStoreRevision: request.expectedStoreRevision)
        guard !snapshot.rows.contains(where: { $0.pairing?.credential.id == identity.resourceID }),
              snapshot.history.retirements.filter({ $0.resource == identity && $0.originalOperation == original }).count == 1,
              snapshot.bindings.allSatisfy({ !$0.identity.conflicts(with: identity) }) else {
            throw failure(.userRejected, scope: partition.scope)
        }
        guard !Task.isCancelled else { throw failure(.cancelled, scope: partition.scope) }
        return try RecoveryHoldResolutionApproval(request: request, approvingOwner: .pairing)
    }

    private func matches(_ binding: RecoveryBindingPayload, _ row: DeviceOwnerRow,
                         physical: RecoveryPhysicalResourceIdentity) -> Bool {
        binding.holder == .devices && binding.identity == physical
            && binding.sourceRecordDigest == row.keyDigest && binding.operation == row.operation
            && binding.sourceRevision >= row.revision && binding.sourceRevision <= row.scopeRevision.value
    }

    private func protectedEntry(_ record: PairingRecordRef, target: DeviceOwnerSnapshot,
                                deadline: MonotonicDeadline, acceptingUnbound: Bool = false) async throws -> RecoveryStorageEntry {
        let partition = try RecoveryPartition(family: .pairingState, scope: record.scope, storage: .vault)
        let observed = try await vaultEntries(partition: partition, target: target, deadline: deadline)
        let identity = try record.recoveryIdentity()
        let exact = try observed.entries.filter { try RecoveryPhysicalResourceIdentity.from($0.resource) == identity }
        // An exact create-only candidate has protected bytes before the first owner row.
        // Only staging may accept this state. Recovery, authorization and activation still
        // require their own current owner binding.
        let exactUnboundCandidate = acceptingUnbound && observed.issue == .unknownOwner
            && !target.bindings.contains { $0.identity.conflicts(with: identity) }
            && !target.history.retirements.contains { $0.resource.conflicts(with: identity) }
        guard (observed.issue == nil || observed.issue == .unknownOwner), exact.count == 1,
              let value = exact.first, case .vault(let reference, _) = value.resource.reference,
              reference == record.credential, value.state == .stored,
              value.generation == .current || (value.generation == .unavailable && exactUnboundCandidate) else {
            throw failure(.unavailable, scope: record.scope)
        }
        return value
    }

    private func vaultEntries(partition: RecoveryPartition, target: DeviceOwnerSnapshot, deadline: MonotonicDeadline)
        async throws -> (entries: [RecoveryStorageEntry], issue: RecoveryInventoryIssue?, epoch: String)
    {
        let capacity = RecoveryInventoryPage<RecoveryOwnerReference>.capacity
        let bindings = target.bindings.map(\.identity) + target.history.retirements.map(\.resource)
        var entries: [RecoveryStorageEntry] = []
        var seen = Set<UUID>()
        var cursor: String?
        var epoch: String?
        var issue: RecoveryInventoryIssue?
        for _ in 0..<(4096 / capacity) {
            if Task.isCancelled { throw failure(.cancelled, scope: partition.scope) }
            guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, scope: partition.scope) }
            let page: ScopedVaultRecoveryMetadataPage
            do {
                page = try await vault.recoveryMetadataInventoryPage(partition: partition,
                    registeredBindings: bindings, afterAccount: cursor, limit: capacity)
            } catch let error as Failure {
                throw error
            } catch {
                throw failure(.unavailable, scope: partition.scope)
            }
            if Task.isCancelled { throw failure(.cancelled, scope: partition.scope) }
            guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, scope: partition.scope) }
            guard page.revision > 0 else { return ([], page.issue ?? .unavailable, "") }
            guard page.scannedCount <= UInt64(capacity), page.entries.count <= capacity,
                  page.entries.allSatisfy({ $0.resource.key.partition == partition }) else {
                return ([], .corrupt, "")
            }
            let observed = [page.revision, page.metadataEpoch, page.protectionEpoch, page.leaseEpoch].map(String.init).joined(separator: "/")
            guard epoch == nil || epoch == observed else { return ([], .stale, "") }
            epoch = observed
            if let error = page.issue, error != .unknownOwner { return ([], error, observed) }
            issue = issue ?? page.issue
            for entry in page.entries {
                guard seen.insert(entry.resource.key.id).inserted else { return ([], .conflicting, observed) }
                entries.append(entry)
            }
            guard let next = page.nextAccount else { return (entries, issue, observed) }
            guard cursor.map({ $0 < next }) ?? true else { return ([], .stale, observed) }
            cursor = next
        }
        return ([], .partial, epoch ?? "")
    }

    private func page(
        _ request: RecoveryInventoryRequest, entries: [RecoveryOwnerReference],
        observation: String, issue: RecoveryInventoryIssue?
    ) throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        let position = request.after?.scannedCount ?? 0
        guard position <= UInt64(entries.count),
              request.after.map({ cursors[$0.id]?.observation == observation }) ?? true else {
            throw failure(.staleGeneration, scope: request.query.view.revision.scope)
        }
        let revision = request.query.view.revision.value
        let end = min(entries.count, Int(position) + RecoveryInventoryPage<RecoveryOwnerReference>.capacity)
        let next: RecoveryInventoryPageEnd
        if end < entries.count {
            if let existing = cursors.values.first(where: { $0.value.query == request.query
                && $0.value.scannedCount == UInt64(end) && $0.observation == observation }) {
                next = .next(existing.value)
            } else if cursors.count < PrivateStore.maximumConfigurationRows {
                let cursor = try RecoveryInventoryCursor(id: UUID(), query: request.query,
                                                          scannedCount: UInt64(end), inventoryRevision: revision)
                cursors[cursor.id] = Cursor(value: cursor, observation: observation)
                next = .next(cursor)
            } else {
                next = .incomplete(.partial)
            }
        } else if let issue {
            next = .incomplete(issue)
        } else if let existing = attestations[request.query], existing.observation == observation {
            next = .complete(existing.value)
        } else if attestations.count < PrivateStore.maximumConfigurationRows {
            let proof = RecoveryInventoryAttestation(id: UUID(), query: request.query,
                                                    inventoryRevision: revision, scannedCount: UInt64(end))
            attestations[request.query] = Attestation(value: proof, observation: observation)
            next = .complete(proof)
        } else {
            next = .incomplete(.partial)
        }
        return try RecoveryInventoryPage(request: request, entries: Array(entries[Int(position)..<end]), end: next)
    }
}

extension DeviceConnectivityRepository: PairingProtocolOwnerPort {
    func protocolSelection(_ context: DeviceRequestContext) async throws -> PairingProtocolOwnerView {
        try check(context)
        let checkpoint = try await store.configurationGenerationCheckpoint()
        guard checkpoint.state.pending == nil else { throw failure(.unavailable, context) }
        let current = try currentSelection(checkpoint)
        let target = try await store.deviceOwnerSnapshot(scope: context.scope, generations: context.generations,
            schema: schema, expectedStoreRevision: checkpoint.storeRevision)
        try check(context)
        let records = target.rows.compactMap(\.pairing)
        var selected: PairingRecordRef?
        let generations: ContextGenerations
        if current.scope == context.scope {
            let committed = checkpoint.committedReceipts.first { $0.intent.registration.owner == .devices }
            if let identity = committed?.intent.deviceLifecycle?.activatedPairing {
                let matching = records.filter { $0.identity == identity && $0.generations == current.generations }
                guard matching.count == 1, let record = matching.first, record.status == .authenticated else {
                    throw failure(.integrityFailure, context)
                }
                selected = record
            }
            generations = current.generations
        } else {
            generations = target.device?.scopeRevision.generations ?? context.generations
        }
        let usable = records.filter { $0.status == .unverified || $0.status == .authenticated }
        return try PairingProtocolOwnerView(scope: context.scope, revision: current.ownerRevision,
            generations: generations, selected: selected, available: Set(usable.map(\.peer.protocolKind)))
    }

    func activateProtocol(_ record: PairingRecordRef, context: DeviceRequestContext,
                          expectedSelectionRevision: UInt64) async throws -> PairingProtocolOwnerView {
        try check(context)
        let checkpoint = try await store.configurationGenerationCheckpoint()
        guard checkpoint.state.pending == nil else { throw failure(.unavailable, context) }
        let current = try currentSelection(checkpoint)
        guard current.ownerRevision == expectedSelectionRevision,
              current.scope.deviceID == nil || current.scope == context.scope else {
            throw failure(.staleGeneration, context)
        }
        let target = try await store.deviceOwnerSnapshot(scope: context.scope, generations: context.generations,
            schema: schema, expectedStoreRevision: checkpoint.storeRevision)
        guard target.rows.contains(where: { $0.pairing == record && record.status == .unverified }) else {
            throw failure(.staleGeneration, context)
        }
        let receipt = try await commit(.select(record), context: context, expected: target.writeRevision,
                                       expectedSelectionRevision: expectedSelectionRevision)
        guard receipt.ownerCommit != nil, receipt.intent.operation == context.operation,
              receipt.intent.deviceLifecycle?.activatedPairing == record.identity,
              receipt.intent.proposed.scope == record.scope,
              receipt.intent.proposed.generations == record.generations else {
            throw failure(.unknownOutcome, context)
        }
        let selected = try PairingRecordRef(identity: record.identity, peer: record.peer, revision: record.revision,
            formatVersion: record.formatVersion, credential: record.credential, scope: record.scope,
            generations: record.generations, status: .authenticated)
        let available = Set(target.rows.compactMap(\.pairing).filter {
            $0.status == .unverified || $0.status == .authenticated
        }.map(\.peer.protocolKind))
        return try PairingProtocolOwnerView(scope: context.scope, revision: receipt.intent.proposed.ownerRevision,
                                          generations: context.generations, selected: selected, available: available)
    }
}
