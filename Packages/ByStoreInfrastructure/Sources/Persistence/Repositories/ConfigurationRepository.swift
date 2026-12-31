import CryptoKit
import Foundation
@_spi(PrivateStore) import ByStoreDomain

/// Typed reason that an M02 retained-reference inventory cannot claim complete coverage.
/// These results describe Configuration's metadata scan only; they are not M08 artifact outcomes.
public enum ConfigurationRetainedReferenceInventoryIssue: String, Hashable, Sendable {
    case invalidRequest
    case partial
    case unavailable
    case stale
    case unknown
    case unsupported
    case corrupt
    case cancelled
}

/// A validated M02 metadata row. `reference` contains opaque owner references and approval
/// metadata, never protected artifact bytes. M02 does not verify that the original M08 artifact
/// still exists or remains authorized for retention.
public struct ConfigurationRetainedReferenceInventoryEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public enum OriginalArtifactAvailability: String, Hashable, Sendable {
        case notVerifiedByConfiguration
    }

    public let reference: ConfigurationRetainedReference
    public let recordOperation: OperationIdentity
    public let recordRevision: UInt64
    public let originalArtifactAvailability: OriginalArtifactAvailability

    init(
        reference: ConfigurationRetainedReference,
        recordOperation: OperationIdentity,
        recordRevision: UInt64
    ) {
        self.reference = reference
        self.recordOperation = recordOperation
        self.recordRevision = recordRevision
        self.originalArtifactAvailability = .notVerifiedByConfiguration
    }

    public var description: String { "ConfigurationRetainedReferenceInventoryEntry(<redacted>)" }
    public var debugDescription: String { description }
}

/// Local terminal evidence that M02 enumerated the requested scope at one private-store
/// revision. It is not a registered M08 owner attestation and cannot authorize resource release.
public struct ConfigurationRetainedReferenceInventoryCoverage: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: Scope
    public let revision: StoreRevision
    public let scannedRecordCount: UInt64
    public let retainedReferenceCount: UInt64

    init(scope: Scope, revision: StoreRevision, scannedRecordCount: UInt64, retainedReferenceCount: UInt64) {
        self.scope = scope
        self.revision = revision
        self.scannedRecordCount = scannedRecordCount
        self.retainedReferenceCount = retainedReferenceCount
    }

    public var description: String { "ConfigurationRetainedReferenceInventoryCoverage(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ConfigurationRetainedReferenceInventoryPageEnd: Hashable, Sendable {
    case next(ConfigurationRetainedReferenceInventoryCursor)
    case complete(ConfigurationRetainedReferenceInventoryCoverage)
    case incomplete(ConfigurationRetainedReferenceInventoryIssue)
}

/// One bounded page of M02-owned retained-reference metadata. Empty continuation pages are
/// permitted because the scan keyset also examines validated rows outside the requested scope;
/// callers must continue until `complete` or stop on an explicit `incomplete` result.
public struct ConfigurationRetainedReferenceInventoryPage: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let maximumPageSize = 128

    public let scope: Scope
    public let revision: StoreRevision?
    public let pageSize: Int
    public let entries: [ConfigurationRetainedReferenceInventoryEntry]
    public let end: ConfigurationRetainedReferenceInventoryPageEnd

    init(
        scope: Scope,
        revision: StoreRevision?,
        pageSize: Int,
        entries: [ConfigurationRetainedReferenceInventoryEntry],
        end: ConfigurationRetainedReferenceInventoryPageEnd
    ) {
        self.scope = scope
        self.revision = revision
        self.pageSize = pageSize
        self.entries = entries
        self.end = end
    }

    public var description: String { "ConfigurationRetainedReferenceInventoryPage(<redacted>)" }
    public var debugDescription: String { description }
}

/// M02's durable owner implementation.  The repository owns orchestration around the existing
/// M17 private store; it does not introduce a second database, a new Domain model, or an effect
/// executor for owner settings.
public actor ConfigurationRepository: ProviderRegistryConfigurationImporting, M01LaunchStatePersistencePort {
    public typealias CurrentGenerations = @Sendable (SettingScope) async throws -> ContextGenerations

    private struct SnapshotSubscription {
        let continuation: AsyncThrowingStream<ConfigSnapshot, Error>.Continuation
        var initialized: Bool
        var lastDelivered: ConfigSnapshot?
        var pending: ConfigSnapshot?
    }

    private let store: PrivateStore
    private let storeSchema: StoreSchema
    private let settingSchema: SettingSchema
    private let definitions: [SettingID: SettingDefinition]
    private let generationsProvider: CurrentGenerations
    private let clock: any MonotonicClock
    private let generationFence: any ConfigurationGenerationFence
    private let artifactReader: (any ConfigurationArtifactReader)?
    private let retentionAuthority: (any ConfigurationRetentionAuthority)?
    private let providerRegistryFiles: (any ProviderRegistryArtifactReader & ConfigurationRetentionAuthority)?
    private var snapshotSubscriptions: [SettingScope: [UUID: SnapshotSubscription]] = [:]

    /// Creates a repository with independently supplied current-generation evidence.  A frozen
    /// operation context is never treated as proof that the live account/device generations are
    /// still current.
    public init(
        store: PrivateStore,
        schema: StoreSchema,
        settingSchema: SettingSchema,
        currentGenerations: @escaping CurrentGenerations,
        clock: any MonotonicClock,
        generationFence: any ConfigurationGenerationFence,
        artifactReader: (any ConfigurationArtifactReader)? = nil,
        retentionAuthority: (any ConfigurationRetentionAuthority)? = nil,
        providerRegistryFiles: (any ProviderRegistryArtifactReader & ConfigurationRetentionAuthority)? = nil
    ) {
        self.store = store
        self.storeSchema = schema
        self.settingSchema = settingSchema
        self.definitions = Dictionary(uniqueKeysWithValues: settingSchema.registry.descriptors.map {
            ($0.id, $0.definition)
        })
        self.generationsProvider = currentGenerations
        self.clock = clock
        self.generationFence = generationFence
        self.artifactReader = artifactReader
        self.retentionAuthority = retentionAuthority
        self.providerRegistryFiles = providerRegistryFiles
    }

    /// Convenience initializer for deterministic fixtures whose generation source is a fixed,
    /// explicitly supplied value.  The value is still independent from each request's context.
    public init(
        store: PrivateStore,
        schema: StoreSchema,
        settingSchema: SettingSchema,
        currentGenerations: ContextGenerations,
        clock: any MonotonicClock,
        generationFence: any ConfigurationGenerationFence,
        artifactReader: (any ConfigurationArtifactReader)? = nil,
        retentionAuthority: (any ConfigurationRetentionAuthority)? = nil
    ) {
        self.init(
            store: store,
            schema: schema,
            settingSchema: settingSchema,
            currentGenerations: { _ in currentGenerations },
            clock: clock,
            generationFence: generationFence,
            artifactReader: artifactReader,
            retentionAuthority: retentionAuthority
        )
    }

    public init(
        store: PrivateStore,
        schema: StoreSchema,
        settingSchema: SettingSchema,
        currentGenerations: ContextGenerations,
        generationFence: any ConfigurationGenerationFence,
        artifactReader: (any ConfigurationArtifactReader)? = nil,
        retentionAuthority: (any ConfigurationRetentionAuthority)? = nil
    ) {
        self.init(
            store: store,
            schema: schema,
            settingSchema: settingSchema,
            currentGenerations: currentGenerations,
            clock: ConfigurationRepositorySystemClock(),
            generationFence: generationFence,
            artifactReader: artifactReader,
            retentionAuthority: retentionAuthority
        )
    }

    /// Compatibility convenience for callers that have the accepted CFG-0001 definitions but
    /// have not assembled a descriptor registry themselves.  Definition defaults are treated as
    /// upstream defaults; no byStore override is invented by this initializer.
    public init(
        store: PrivateStore,
        schema: StoreSchema,
        definitions: [SettingID: SettingDefinition],
        currentGenerations: @escaping CurrentGenerations,
        clock: any MonotonicClock,
        generationFence: any ConfigurationGenerationFence,
        artifactReader: (any ConfigurationArtifactReader)? = nil,
        retentionAuthority: (any ConfigurationRetentionAuthority)? = nil
    ) throws {
        let descriptors = try definitions.values
            .sorted { $0.id.rawValue < $1.id.rawValue }
            .map { try SettingDescriptor(definition: $0) }
        try self.init(
            store: store,
            schema: schema,
            settingSchema: SettingSchema(descriptors: descriptors),
            currentGenerations: currentGenerations,
            clock: clock,
            generationFence: generationFence,
            artifactReader: artifactReader,
            retentionAuthority: retentionAuthority
        )
    }

    public init(
        store: PrivateStore,
        schema: StoreSchema,
        definitions: [SettingID: SettingDefinition],
        currentGenerations: ContextGenerations,
        clock: any MonotonicClock,
        generationFence: any ConfigurationGenerationFence,
        artifactReader: (any ConfigurationArtifactReader)? = nil,
        retentionAuthority: (any ConfigurationRetentionAuthority)? = nil
    ) throws {
        try self.init(
            store: store,
            schema: schema,
            definitions: definitions,
            currentGenerations: { _ in currentGenerations },
            clock: clock,
            generationFence: generationFence,
            artifactReader: artifactReader,
            retentionAuthority: retentionAuthority
        )
    }

    public init(
        store: PrivateStore,
        schema: StoreSchema,
        definitions: [SettingID: SettingDefinition],
        currentGenerations: ContextGenerations,
        generationFence: any ConfigurationGenerationFence,
        artifactReader: (any ConfigurationArtifactReader)? = nil,
        retentionAuthority: (any ConfigurationRetentionAuthority)? = nil
    ) throws {
        try self.init(
            store: store,
            schema: schema,
            definitions: definitions,
            currentGenerations: currentGenerations,
            clock: ConfigurationRepositorySystemClock(),
            generationFence: generationFence,
            artifactReader: artifactReader,
            retentionAuthority: retentionAuthority
        )
    }

    public func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        let generations = try await currentGenerations(for: scope)
        try await openStore(scope: scope.identity)
        if let snapshot = try await store.readLatestConfiguration(
            scope: scope,
            generations: generations,
            schema: storeSchema
        ) {
            try await verifyCurrentGenerations(
                scope: scope,
                expected: generations,
                operation: nil
            )
            guard snapshot.scope == scope else {
                throw ConfigurationRepositoryFailure.integrity(scope: scope.identity)
            }
            try validateSnapshotIntegrity(snapshot, operation: nil)
            return snapshot
        }
        try await verifyCurrentGenerations(
            scope: scope,
            expected: generations,
            operation: nil
        )
        let snapshot = try emptySnapshot(scope: scope)
        try validateSnapshotIntegrity(snapshot, operation: nil)
        return snapshot
    }

    /// Registers before reading so a commit racing the initial read is either included by that
    /// read or queued for delivery. Only snapshots that have passed the same complete M02
    /// integrity check as ordinary reads are emitted.
    public func observeSnapshots(_ scope: SettingScope) async throws -> AsyncThrowingStream<ConfigSnapshot, Error> {
        let id = UUID()
        let pair = AsyncThrowingStream<ConfigSnapshot, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var subscriptions = snapshotSubscriptions[scope] ?? [:]
        subscriptions[id] = SnapshotSubscription(
            continuation: pair.continuation, initialized: false, lastDelivered: nil, pending: nil
        )
        snapshotSubscriptions[scope] = subscriptions
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSnapshotObserver(scope: scope, id: id) }
        }

        do {
            var initial = try await snapshot(scope)
            guard !Task.isCancelled else {
                throw ConfigurationRepositoryFailure.cancelled(scope: scope.identity)
            }
            guard initial.scope == scope else {
                throw ConfigurationRepositoryFailure.integrity(scope: scope.identity)
            }
            guard var subscription = snapshotSubscriptions[scope]?[id] else {
                throw ConfigurationRepositoryFailure.cancelled(scope: scope.identity)
            }
            if let pending = subscription.pending {
                if pending.revision.rawValue > initial.revision.rawValue {
                    initial = pending
                } else if pending.revision == initial.revision, pending != initial {
                    throw ConfigurationRepositoryFailure.integrity(scope: scope.identity)
                }
            }
            subscription.initialized = true
            subscription.lastDelivered = initial
            subscription.pending = nil
            snapshotSubscriptions[scope]?[id] = subscription
            pair.continuation.yield(initial)
            return pair.stream
        } catch {
            removeSnapshotObserver(scope: scope, id: id)
            let failure = error as? Failure ?? ConfigurationRepositoryFailure.unavailable(scope: scope.identity)
            pair.continuation.finish(throwing: failure)
            throw failure
        }
    }

    /// Enumerates M02's persisted retained-reference metadata for one exact scope. Pages are
    /// bounded, ordered by the private store's stable key fingerprint and bound to its
    /// installation-wide revision. A cursor can continue after the store is reopened because it
    /// contains no process-local scan/session identifier. This read never checks or changes the
    /// original artifact owner's lifecycle state, and it never authorizes release or deletion.
    public func retainedReferenceInventoryPage(
        for scope: Scope,
        after cursor: ConfigurationRetainedReferenceInventoryCursor? = nil,
        limit: Int = ConfigurationRetainedReferenceInventoryPage.maximumPageSize
    ) async -> ConfigurationRetainedReferenceInventoryPage {
        guard (1...ConfigurationRetainedReferenceInventoryPage.maximumPageSize).contains(limit) else {
            return ConfigurationRetainedReferenceInventoryPage(
                scope: scope,
                revision: nil,
                pageSize: limit,
                entries: [],
                end: .incomplete(.invalidRequest)
            )
        }
        do {
            try await openStore(scope: scope)
            return await store.configurationRetainedReferenceInventoryPage(
                scope: scope,
                after: cursor,
                limit: limit,
                schema: storeSchema
            )
        } catch {
            let issue: ConfigurationRetainedReferenceInventoryIssue
            if let failure = error as? Failure {
                switch failure.code {
                case .cancelled: issue = .cancelled
                case .staleGeneration: issue = .stale
                case .integrityFailure: issue = .corrupt
                case .invalidInput: issue = .invalidRequest
                case .unavailable, .persistenceFailure: issue = .unavailable
                default: issue = .unknown
                }
            } else {
                issue = .unknown
            }
            return ConfigurationRetainedReferenceInventoryPage(
                scope: scope,
                revision: nil,
                pageSize: limit,
                entries: [],
                end: .incomplete(issue)
            )
        }
    }

    public func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        guard draft.applicationLaunchState == nil else {
            throw ConfigurationRepositoryFailure.invalid(
                operation: draft.context.operationID,
                scope: draft.scope.identity
            )
        }
        return try await previewInternal(
            draft,
            expectedRevision: expectedRevision,
            allowsM01LaunchState: false
        )
    }

    /// M01-owned P01 metadata is persisted through the same M02 snapshot CAS and private-store
    /// transaction, but it is not an ordinary preference edit and cannot be submitted through
    /// ConfigurationPort.preview/commit. A changed last-good reference is checked against the
    /// exact current target revision before this installation-global transaction is prepared.
    public func persistApplicationLaunchState(
        _ state: M01LaunchState,
        installationScope: SettingScope,
        expectedSnapshotID: ConfigSnapshotID,
        context: FrozenContext
    ) async throws -> ConfigSnapshot {
        guard installationScope.kind == .global,
              expectedSnapshotID.scope == installationScope.identity,
              expectedSnapshotID.schemaVersion == settingSchema.version,
              context.scope == installationScope.identity,
              context.configurationRevision == expectedSnapshotID.revision,
              state.lastGoodScope == nil
                || state.lastGoodScope?.settingScope.identity.installationID == installationScope.identity.installationID else {
            throw ConfigurationRepositoryFailure.invalid(
                operation: context.operationID,
                scope: installationScope.identity
            )
        }

        let current = try await snapshot(installationScope)
        guard current.id == expectedSnapshotID else {
            throw ConfigurationRepositoryFailure.stale(
                operation: context.operationID,
                scope: installationScope.identity
            )
        }

        if let reference = state.lastGoodScope,
           reference != current.applicationLaunchState?.lastGoodScope {
            let target = try await snapshot(reference.settingScope)
            guard target.scope.identity.installationID == installationScope.identity.installationID,
                  target.scope.kind != .global,
                  target.id == reference.snapshotID else {
                throw ConfigurationRepositoryFailure.stale(
                    operation: context.operationID,
                    scope: reference.settingScope.identity
                )
            }
        }

        let draft: ConfigDraft
        do {
            draft = try ConfigDraft(
                scope: installationScope,
                baseSnapshotID: expectedSnapshotID,
                context: context,
                changes: [],
                applicationLaunchState: state
            )
        } catch {
            throw ConfigurationRepositoryFailure.invalid(
                operation: context.operationID,
                scope: installationScope.identity
            )
        }
        let plan = try await previewInternal(
            draft,
            expectedRevision: expectedSnapshotID.revision.rawValue,
            allowsM01LaunchState: true
        )
        return try await commitInternal(plan, allowsM01LaunchState: true)
    }

    private func previewInternal(
        _ draft: ConfigDraft,
        expectedRevision: UInt64,
        allowsM01LaunchState: Bool
    ) async throws -> ChangePlan {
        guard allowsM01LaunchState || draft.applicationLaunchState == nil else {
            throw ConfigurationRepositoryFailure.invalid(
                operation: draft.context.operationID,
                scope: draft.scope.identity
            )
        }
        let generations = try await currentGenerations(for: draft.scope)
        let now = Date()
        try validateRequestDeadline(draft.context, scope: draft.scope)
        try await openStore(scope: draft.scope.identity, operation: draft.context.operationID)
        let current = try await currentSnapshot(
            scope: draft.scope,
            generations: generations,
            operation: draft.context.operationID
        )
        try await verifyCurrentGenerations(
            scope: draft.scope,
            expected: generations,
            operation: draft.context.operationID
        )
        try validateRequestDeadline(draft.context, scope: draft.scope)
        let candidate = try ConfigurationCandidate(draft: draft)
        let schemaValidation = try settingSchema.validate(
            candidate,
            against: current,
            expectedRevision: expectedRevision,
            currentGenerations: generations,
            at: now
        )
        guard schemaValidation.isValid else {
            throw ConfigurationRepositoryFailure.invalid(
                operation: draft.context.operationID,
                scope: draft.scope.identity
            )
        }
        let validation = try draft.validate(
            against: current,
            definitions: definitions,
            expectedRevision: expectedRevision,
            currentGenerations: generations,
            at: now
        )
        guard validation.isValid else {
            throw ConfigurationRepositoryFailure.invalid(
                operation: draft.context.operationID,
                scope: draft.scope.identity
            )
        }
        return try ChangePlan(id: UUID(), validation: validation)
    }

    public func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        guard plan.validation.applicationLaunchStateCandidate == nil else {
            throw ConfigurationRepositoryFailure.invalid(
                operation: plan.validation.context.operationID,
                scope: plan.scope.identity
            )
        }
        return try await commitInternal(plan, allowsM01LaunchState: false)
    }

    private func commitInternal(
        _ plan: ChangePlan,
        allowsM01LaunchState: Bool
    ) async throws -> ConfigSnapshot {
        guard allowsM01LaunchState || plan.validation.applicationLaunchStateCandidate == nil else {
            throw ConfigurationRepositoryFailure.invalid(
                operation: plan.validation.context.operationID,
                scope: plan.scope.identity
            )
        }
        let context = plan.validation.context
        let scope = plan.scope
        try validateRequestDeadline(context, scope: scope)
        try await openStore(scope: scope.identity, operation: context.operationID)
        let initialStoreRevision = try await store.recoveryStoreRevision(schema: storeSchema)
        let generations = try await currentGenerations(for: scope)
        guard context.generations == generations else {
            throw ConfigurationRepositoryFailure.stale(operation: context.operationID, scope: scope.identity)
        }
        let current = try await currentSnapshot(
            scope: scope,
            generations: generations,
            operation: context.operationID
        )
        try await verifyCurrentGenerations(
            scope: scope,
            expected: generations,
            operation: context.operationID
        )
        try validateRequestDeadline(context, scope: scope)
        let originalOwner = plan.importCandidate?.registryFileName == nil ? artifactReader as? ArtifactsRepository : nil
        let operation: OperationIdentity
        if let originalOwner, let candidate = plan.importCandidate {
            guard originalOwner.belongs(to: store) else {
                throw ConfigurationRepositoryFailure.stale(operation: context.operationID, scope: scope.identity)
            }
            let deadline = try mutationDeadline(endingAt: context.deadline.instant, context: context, scope: scope)
            operation = try await originalOwner.configurationImportOperation(
                for: candidate.artifact, scope: scope, generations: generations, deadline: deadline)
            guard operation.operationID == context.operationID, operation.attemptID.rawValue == plan.id else {
                throw ConfigurationRepositoryFailure.stale(operation: context.operationID, scope: scope.identity)
            }
        } else {
            operation = OperationIdentity(operationID: context.operationID, attemptID: AttemptID(rawValue: plan.id))
        }
        let requestDigest = try ConfigurationCommitRequest(plan).digest()

        // An unknown-after-save retry may observe a later snapshot after another legitimate
        // configuration commit. Reconcile against the exact immutable snapshot row and persisted
        // operation attempt; matching only a revision or service acknowledgement is insufficient.
        if let committed = try await store.configurationCommit(
            snapshotID: plan.proposedSnapshotID,
            scope: scope,
            generations: generations,
            schema: storeSchema
        ) {
            try await verifyCurrentGenerations(
                scope: scope,
                expected: generations,
                operation: context.operationID
            )
            try validateReconciliation(
                plan,
                currentGenerations: generations,
                at: Date()
            )
            guard committed.operation == operation, committed.requestDigest == requestDigest else {
                throw ConfigurationRepositoryFailure.stale(
                    operation: context.operationID,
                    scope: scope.identity
                )
            }
            try validateSnapshotIntegrity(committed.snapshot, operation: context.operationID)
            if let importCandidate = plan.importCandidate {
                guard let retained = try await store.configurationRetention(
                    id: plan.id,
                    scope: scope.identity,
                    generations: generations
                ),
                retained.operation == operation,
                retained.artifact == importCandidate.artifact,
                retained.registryFileName == importCandidate.registryFileName,
                retained.state == .retained else {
                    // A snapshot row without its owner-issued retention receipt is not a
                    // complete import commit. Do not reinterpret a partial or forged row as a
                    // successful retry.
                    throw ConfigurationRepositoryFailure.unknownAfterAuthorityChange(
                        operation: context.operationID,
                        scope: scope.identity
                    )
                }
            }
            return committed.snapshot
        }

        let proposed = try materialize(plan: plan, current: current)

        try validatePlanAgainstSchema(
            plan,
            current: current,
            generations: generations
        )
        try plan.validateForCommit(
            current: current,
            currentGenerations: generations,
            at: Date()
        )
        let expectedStoreRevision = try await store.revision(
            for: scope.identity,
            generations: generations
        )
        try await verifyCurrentGenerations(
            scope: scope,
            expected: generations,
            operation: context.operationID
        )
        try validateRequestDeadline(context, scope: scope)
        let requestDeadline = try mutationDeadline(
            endingAt: min(context.deadline.instant, plan.authorization?.expiresAt ?? context.deadline.instant),
            context: context,
            scope: scope
        )
        let preparedRetention = try await prepareRetention(
            for: plan,
            current: current,
            operation: operation,
            scope: scope,
            generations: generations,
            deadline: requestDeadline
        )
        var mutationSubmitted = false
        var retentionCleanupAttempted = false
        do {
            let deadline: MonotonicDeadline
            let observedStoreRevision: StoreRevision
            let mutationRevision: StoreRevision
            if let preparedRetention {
                // M08 may durably prepare its retention approval in the same store. Take the
                // final checkpoint after that step and prove the original base and owner
                // generations are still current before using it.
                observedStoreRevision = try await store.recoveryStoreRevision(schema: storeSchema)
                let base = try await currentSnapshot(scope: scope, generations: generations, operation: operation.operationID)
                mutationRevision = try await store.revision(for: scope.identity, generations: generations)
                // A durable M08 approval advances the same scope's storage revision. The
                // configuration base and generations must still match, and M17 verifies the
                // exact approval and rechecks both revisions in its writer.
                guard base.id == current.id,
                      originalOwner != nil
                        ? mutationRevision.value >= preparedRetention.approval.authorityRevision
                        : mutationRevision == expectedStoreRevision else {
                    throw ConfigurationRepositoryFailure.stale(operation: operation.operationID, scope: scope.identity)
                }
                try await verifyCurrentGenerations(scope: scope, expected: generations, operation: operation.operationID)
                let approvalDeadline = try mutationDeadline(
                    endingAt: preparedRetention.approval.expiresAt, context: context, scope: scope
                )
                deadline = MonotonicDeadline(instant: min(
                    requestDeadline.instant, preparedRetention.lease.deadline.instant, approvalDeadline.instant
                ))
            } else {
                deadline = requestDeadline
                observedStoreRevision = initialStoreRevision
                mutationRevision = expectedStoreRevision
            }
            let mutation = try makeMutation(
                plan: plan,
                proposed: proposed,
                operation: operation,
                generations: generations,
                deadline: deadline,
                retainedReference: preparedRetention?.reference
            )
            let registryFiles = preparedRetention?.reader as? ProviderRegistryFileAccess
            mutationSubmitted = true
            let receipt = try await generationFence.withExclusiveMutation(
                scope: scope.identity,
                expected: generations,
                operation: operation,
                deadline: deadline
            ) {
                try await self.store.commitConfiguration(
                    mutation,
                    expectedRevision: mutationRevision,
                    observedStoreRevision: observedStoreRevision,
                    requestDigest: requestDigest,
                    applicationMetadataOnly: allowsM01LaunchState, registryFiles: registryFiles,
                    artifactFiles: originalOwner?.configurationArtifactFiles
                )
            }
            switch receipt.disposition {
            case .committed:
                // Persistence has confirmed a write, but the frozen generation is not current
                // authority. Remember the observers that were watching that generation before
                // suspending for the independent post-commit check.
                let observersBeforeVerification = Set(snapshotSubscriptions[scope].map { Array($0.keys) } ?? [])
                do {
                    try await verifyCurrentGenerations(
                        scope: scope,
                        expected: generations,
                        operation: context.operationID
                    )
                } catch {
                    // Persistence is durable, but a cancelled authority read did not prove that
                    // the frozen generation is still current. Do not publish this row to old-
                    // generation observers or report it as the current accepted snapshot. The
                    // port's after-commit guarantee concerns cancellation of the observation
                    // subscription, which is independent from this required authority check.
                    let unknown = ConfigurationRepositoryFailure.unknownAfterAuthorityChange(
                        operation: context.operationID,
                        scope: scope.identity
                    )
                    finishSnapshotObservers(
                        scope: scope,
                        ids: observersBeforeVerification,
                        failure: unknown
                    )
                    throw unknown
                }
                // Publish only after independent authority verification. This still precedes
                // retention cleanup, so a cleanup failure cannot hide a valid durable revision.
                publishCommittedSnapshot(proposed)
                retentionCleanupAttempted = true
                do {
                    try await finishRetention(preparedRetention, committed: true)
                } catch {
                    // The store has committed. A temporary lease-cleanup failure is a recovery
                    // obligation, never ordinary success; exact retry will read the durable row.
                    throw ConfigurationRepositoryFailure.unknownAfterAuthorityChange(
                        operation: context.operationID,
                        scope: scope.identity
                    )
                }
                return proposed
            case .unknown(let failure):
                retentionCleanupAttempted = true
                do {
                    try await finishRetention(preparedRetention, committed: false, outcomeUnknown: true)
                } catch {
                    throw ConfigurationRepositoryFailure.unknownAfterAuthorityChange(
                        operation: context.operationID,
                        scope: scope.identity
                    )
                }
                throw failure
            }
        } catch {
            if !retentionCleanupAttempted {
                let unknown = mutationSubmitted && isUnknownOutcome(error)
                do {
                    try await finishRetention(
                        preparedRetention,
                        committed: false,
                        outcomeUnknown: unknown
                    )
                } catch {
                    // Cleanup failures are surfaced so the owner can reconcile an expiring
                    // lease or approval instead of silently leaking a temporary resource.
                    throw error
                }
            }
            throw error
        }
    }

    private func makeMutation(
        plan: ChangePlan,
        proposed: ConfigSnapshot,
        operation: OperationIdentity,
        generations: ContextGenerations,
        deadline: MonotonicDeadline,
        retainedReference: ConfigurationRetainedReference?
    ) throws -> OwnerMutationPlan {
        var mutations: [OwnerStoreMutation] = [.upsert(.configuration(proposed))]
        if let retainedReference {
            mutations.append(.upsert(.configurationRetention(retainedReference)))
        }
        return try OwnerMutationPlan(
            id: plan.id,
            owner: .configuration,
            operation: operation,
            scope: plan.scope.identity,
            generations: generations,
            deadline: deadline,
            mutations: mutations
        )
    }

    private func publishCommittedSnapshot(_ snapshot: ConfigSnapshot) {
        guard var subscriptions = snapshotSubscriptions[snapshot.scope] else { return }
        var ended: [UUID] = []
        for (id, current) in subscriptions {
            var subscription = current
            if !subscription.initialized {
                if let pending = subscription.pending {
                    if snapshot.revision.rawValue > pending.revision.rawValue {
                        subscription.pending = snapshot
                    } else if snapshot.revision == pending.revision, snapshot != pending {
                        subscription.continuation.finish(throwing: ConfigurationRepositoryFailure.integrity(
                            scope: snapshot.scope.identity
                        ))
                        ended.append(id)
                        continue
                    }
                } else {
                    subscription.pending = snapshot
                }
            } else if let last = subscription.lastDelivered {
                if snapshot.revision.rawValue > last.revision.rawValue {
                    subscription.lastDelivered = snapshot
                    subscription.continuation.yield(snapshot)
                } else if snapshot.revision == last.revision, snapshot != last {
                    subscription.continuation.finish(throwing: ConfigurationRepositoryFailure.integrity(
                        scope: snapshot.scope.identity
                    ))
                    ended.append(id)
                    continue
                }
            }
            subscriptions[id] = subscription
        }
        for id in ended { subscriptions.removeValue(forKey: id) }
        snapshotSubscriptions[snapshot.scope] = subscriptions.isEmpty ? nil : subscriptions
    }

    private func removeSnapshotObserver(scope: SettingScope, id: UUID) {
        guard var subscriptions = snapshotSubscriptions[scope] else { return }
        subscriptions.removeValue(forKey: id)
        snapshotSubscriptions[scope] = subscriptions.isEmpty ? nil : subscriptions
    }

    private func finishSnapshotObservers(scope: SettingScope, ids: Set<UUID>, failure: Failure) {
        guard var subscriptions = snapshotSubscriptions[scope] else { return }
        for id in ids {
            guard let subscription = subscriptions.removeValue(forKey: id) else { continue }
            subscription.continuation.finish(throwing: failure)
        }
        snapshotSubscriptions[scope] = subscriptions.isEmpty ? nil : subscriptions
    }

    private struct PreparedRetention: Sendable {
        let reader: any ConfigurationArtifactReader
        let authority: any ConfigurationRetentionAuthority
        let lease: ConfigurationArtifactLease
        let approval: ConfigurationRetentionApproval
        let reference: ConfigurationRetainedReference
    }

    /// Plans hold no borrowed lease or approval. The owner is consulted again only at commit,
    /// after bounded content and candidate validation, then the retained reference is committed
    /// atomically with the active configuration snapshot.
    private func prepareRetention(
        for plan: ChangePlan,
        current: ConfigSnapshot,
        operation: OperationIdentity,
        scope: SettingScope,
        generations: ContextGenerations,
        deadline: MonotonicDeadline
    ) async throws -> PreparedRetention? {
        guard let candidateReference = plan.importCandidate else { return nil }
        let registryOwner = candidateReference.registryFileName == nil ? nil : providerRegistryFiles
        guard let reader: any ConfigurationArtifactReader = registryOwner ?? artifactReader,
              let authority: any ConfigurationRetentionAuthority = registryOwner ?? retentionAuthority else {
            throw ConfigurationRepositoryFailure.unavailable(operation: operation.operationID, scope: scope.identity)
        }
        let request = try ConfigurationArtifactReadRequest(
            artifact: candidateReference.artifact,
            operation: operation,
            scope: scope,
            generations: generations,
            deadline: deadline
        )
        let lease = try await reader.acquire(request)
        var approval: ConfigurationRetentionApproval?
        do {
            try lease.validate(request: request, at: clock.now())
            guard lease.protectedFile.operation == operation else {
                throw ConfigurationRepositoryFailure.stale(operation: operation.operationID, scope: scope.identity)
            }
            if candidateReference.registryFileName != nil {
                let (draft, coalescedRows) = try await providerRegistryDraft(
                    reader: reader, lease: lease, request: request,
                    current: current, context: plan.validation.context
                )
                guard plan.providerRegistryCandidate == draft.providerRegistry,
                      plan.validation.changes == draft.changes,
                      candidateReference.coalescedRegistryRows == coalescedRows else {
                    throw ConfigurationRepositoryFailure.stale(operation: operation.operationID, scope: scope.identity)
                }
            } else {
                let candidate = try await reader.readCandidate(lease)
                try lease.validate(request: request, at: clock.now())
                guard candidate.scope == scope,
                      candidate.baseSnapshotID == current.id,
                      let candidateContext = candidate.context,
                      candidateContext.operationID == operation.operationID,
                      candidateContext.scope == scope.identity,
                      candidateContext.generations == generations,
                      candidateContext.configurationRevision == current.revision else {
                    throw ConfigurationRepositoryFailure.stale(
                        operation: operation.operationID,
                        scope: scope.identity
                    )
                }
                let validation = try settingSchema.validate(
                    candidate,
                    against: current,
                    expectedRevision: current.revision.rawValue,
                    currentGenerations: generations,
                    at: Date()
                )
                guard validation.isValid,
                      validation.normalizedChanges == plan.validation.changes else {
                    throw ConfigurationRepositoryFailure.stale(
                        operation: operation.operationID,
                        scope: scope.identity
                    )
                }
            }
            let retentionRequest = try ConfigurationRetentionRequest(
                lease: lease,
                action: .retain,
                operation: operation,
                scope: scope,
                generations: generations
            )
            let issuedApproval = try await authority.authorize(retentionRequest)
            approval = issuedApproval
            try issuedApproval.validate(for: retentionRequest, at: Date())
            let reference = try ConfigurationRetainedReference(
                id: plan.id,
                artifact: candidateReference.artifact,
                approval: issuedApproval,
                scope: scope.identity,
                registryFileName: candidateReference.registryFileName
            )
            return PreparedRetention(
                reader: reader,
                authority: authority,
                lease: lease,
                approval: issuedApproval,
                reference: reference
            )
        } catch let primaryError {
            do {
                try await cleanupUncommittedImport(
                    reader: reader,
                    authority: authority,
                    lease: lease,
                    approval: approval
                )
            } catch {
                throw error
            }
            throw primaryError
        }
    }

    /// Known pre-commit cleanup tries both idempotent owner operations. A failed cleanup remains
    /// observable even if the other cleanup operation succeeds.
    private func cleanupUncommittedImport(
        reader: any ConfigurationArtifactReader,
        authority: any ConfigurationRetentionAuthority,
        lease: ConfigurationArtifactLease,
        approval: ConfigurationRetentionApproval?
    ) async throws {
        var firstFailure: (any Error)?
        do {
            try await reader.release(lease)
        } catch {
            firstFailure = error
        }
        if let approval {
            do {
                try await authority.abandon(approval)
            } catch {
                if firstFailure == nil { firstFailure = error }
            }
        }
        if let firstFailure { throw firstFailure }
    }

    private func finishRetention(
        _ prepared: PreparedRetention?,
        committed: Bool,
        outcomeUnknown: Bool = false
    ) async throws {
        guard let prepared else { return }
        var firstFailure: (any Error)?
        do {
            try await prepared.reader.release(prepared.lease)
        } catch {
            firstFailure = error
        }
        if !committed, !outcomeUnknown {
            do {
                try await prepared.authority.abandon(prepared.approval)
            } catch {
                if firstFailure == nil { firstFailure = error }
            }
        }
        if let firstFailure { throw firstFailure }
    }

    private func isUnknownOutcome(_ error: any Error) -> Bool {
        guard let failure = error as? Failure else { return true }
        return failure.code == .unknownOutcome || failure.effectCertainty == .unknown
    }

    /// PrivateStore validates a monotonic deadline inside its transaction. Convert the frozen
    /// wall-clock bound only at the final mutation boundary; the repository still checks the
    /// context before every asynchronous read and before admission.
    private func mutationDeadline(
        endingAt expiration: Date,
        context: FrozenContext,
        scope: SettingScope
    ) throws -> MonotonicDeadline {
        let remaining = expiration.timeIntervalSinceNow
        guard remaining > 0, remaining.isFinite else {
            throw ConfigurationRepositoryFailure.expired(
                operation: context.operationID,
                scope: scope.identity
            )
        }
        let nanoseconds: UInt64
        let scaled = remaining * 1_000_000_000
        if scaled >= Double(UInt64.max) {
            nanoseconds = UInt64.max
        } else {
            nanoseconds = UInt64(max(0, scaled.rounded(.down)))
        }
        do {
            return try MonotonicDeadline.after(nanoseconds: nanoseconds, using: clock)
        } catch {
            throw ConfigurationRepositoryFailure.integrity(
                operation: context.operationID,
                scope: scope.identity
            )
        }
    }

    private func validateReconciliation(
        _ plan: ChangePlan,
        currentGenerations: ContextGenerations,
        at now: Date
    ) throws {
        guard plan.scope == plan.validation.scope,
              currentGenerations == plan.validation.context.generations,
              !plan.validation.context.isExpired(at: now) else {
            throw ConfigurationRepositoryFailure.stale(
                operation: plan.validation.context.operationID,
                scope: plan.scope.identity
            )
        }
        guard !Task.isCancelled else {
            throw ConfigurationRepositoryFailure.cancelled(
                operation: plan.validation.context.operationID,
                scope: plan.scope.identity
            )
        }
        if plan.requiresExplicitAuthorization {
            guard let authorization = plan.authorization else {
                throw ConfigurationRepositoryFailure.invalid(
                    operation: plan.validation.context.operationID,
                    scope: plan.scope.identity
                )
            }
            try authorization.validate(for: plan, at: now)
        }
    }

    /// Raw artifact bytes are intentionally not accepted at this boundary.  The approved Domain
    /// contract supplies only an opaque ArtifactRef. M08 must provide a protected,
    /// revision-bound holder/reader and original-owner retention authority before configuration
    /// can stage an import candidate.
    public func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        guard let artifactReader, retentionAuthority != nil else {
            throw ConfigurationRepositoryFailure.unavailable(scope: scope.identity)
        }
        let generations = try await currentGenerations(for: scope)
        try await openStore(scope: scope.identity)
        let deadline = try MonotonicDeadline.after(nanoseconds: 60_000_000_000, using: clock)
        let operation: OperationIdentity
        if let owner = artifactReader as? ArtifactsRepository {
            guard owner.belongs(to: store) else { throw ConfigurationRepositoryFailure.stale(scope: scope.identity) }
            operation = try await owner.configurationImportOperation(
                for: file, scope: scope, generations: generations, deadline: deadline)
        } else {
            operation = OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID()))
        }
        let planID = operation.attemptID.rawValue
        let current = try await currentSnapshot(
            scope: scope,
            generations: generations,
            operation: operation.operationID
        )
        let request = try ConfigurationArtifactReadRequest(
            artifact: file,
            operation: operation,
            scope: scope,
            generations: generations,
            deadline: deadline
        )
        let lease = try await artifactReader.acquire(request)
        var leaseReleaseAttempted = false
        do {
            try lease.validate(request: request, at: clock.now())
            guard lease.protectedFile.operation == operation else {
                throw ConfigurationRepositoryFailure.stale(operation: operation.operationID, scope: scope.identity)
            }
            let candidate = try await artifactReader.readCandidate(lease)
            try lease.validate(request: request, at: clock.now())
            try await verifyCurrentGenerations(scope: scope, expected: generations, operation: operation.operationID)
            try lease.validate(request: request, at: clock.now())
            guard candidate.scope == scope,
                  candidate.baseSnapshotID == current.id,
                  let candidateContext = candidate.context,
                  candidateContext.operationID == operation.operationID,
                  candidateContext.scope == scope.identity,
                  candidateContext.generations == generations,
                  candidateContext.configurationRevision == current.revision else {
                throw ConfigurationRepositoryFailure.stale(
                    operation: operation.operationID,
                    scope: scope.identity
                )
            }
            let validation = try settingSchema.validate(
                candidate,
                against: current,
                expectedRevision: current.revision.rawValue,
                currentGenerations: generations,
                at: Date()
            )
            guard validation.isValid else {
                throw ConfigurationRepositoryFailure.invalid(operation: operation.operationID, scope: scope.identity)
            }
            let draft = try ConfigDraft(
                scope: scope,
                baseSnapshotID: current.id,
                context: candidateContext,
                changes: validation.normalizedChanges
            )
            let draftValidation = try draft.validate(
                against: current,
                definitions: definitions,
                expectedRevision: current.revision.rawValue,
                currentGenerations: generations,
                at: Date()
            )
            guard draftValidation.isValid else {
                throw ConfigurationRepositoryFailure.invalid(operation: operation.operationID, scope: scope.identity)
            }
            let plan = try ChangePlan(
                id: planID,
                validation: draftValidation,
                importCandidate: try ConfigurationImportCandidate(artifact: file, targetScope: scope)
            )
            // A preview retains only the opaque artifact identity. Commit reacquires and
            // revalidates the bounded lease before obtaining fresh original-owner approval.
            leaseReleaseAttempted = true
            try await artifactReader.release(lease)
            return plan
        } catch {
            if !leaseReleaseAttempted {
                leaseReleaseAttempted = true
                try await artifactReader.release(lease)
            }
            throw error
        }
    }

    public func previewProviderRegistryFile(
        _ file: ArtifactRef, fileName: String, expected: ConfigSnapshotID,
        context: FrozenContext, operation: OperationIdentity, deadline: MonotonicDeadline
    ) async throws -> ChangePlan {
        let scope = try SettingScope(identity: context.scope)
        guard scope.kind == .global, operation.operationID == context.operationID,
              let artifactReader: any ConfigurationArtifactReader = providerRegistryFiles ?? artifactReader,
              providerRegistryFiles != nil || retentionAuthority != nil else {
            throw ConfigurationRepositoryFailure.unavailable(operation: context.operationID, scope: context.scope)
        }
        try validateRequestDeadline(context, scope: scope)
        try await openStore(scope: scope.identity, operation: context.operationID)
        let current = try await snapshot(scope)
        guard current.id == expected, current.revision == context.configurationRevision else {
            throw ConfigurationRepositoryFailure.stale(operation: context.operationID, scope: context.scope)
        }
        try await verifyCurrentGenerations(scope: scope, expected: context.generations, operation: context.operationID)
        let request = try ConfigurationArtifactReadRequest(artifact: file, operation: operation, scope: scope,
                                                           generations: context.generations, deadline: deadline)
        let lease = try await artifactReader.acquire(request)
        let draft: ConfigDraft
        let coalescedRows: Int
        do {
            (draft, coalescedRows) = try await providerRegistryDraft(reader: artifactReader, lease: lease, request: request, current: current, context: context)
        } catch {
            // The borrowed lease is bounded even when the owner cannot release immediately.
            try await artifactReader.release(lease)
            throw error
        }
        try await artifactReader.release(lease)
        try await verifyCurrentGenerations(scope: scope, expected: context.generations, operation: context.operationID)
        let validation = try draft.validate(against: current, definitions: definitions,
                                           expectedRevision: current.revision.rawValue, currentGenerations: context.generations, at: Date())
        guard validation.isValid else {
            throw ConfigurationRepositoryFailure.invalid(operation: context.operationID, scope: context.scope)
        }
        let reference = try ConfigurationImportCandidate(
            artifact: file, targetScope: scope, registryFileName: fileName, coalescedRegistryRows: coalescedRows
        )
        return try ChangePlan(id: operation.attemptID.rawValue, validation: validation, importCandidate: reference)
    }

    private func providerRegistryDraft(
        reader: any ConfigurationArtifactReader, lease: ConfigurationArtifactLease,
        request: ConfigurationArtifactReadRequest, current: ConfigSnapshot, context: FrozenContext
    ) async throws -> (ConfigDraft, Int) {
        try lease.validate(request: request, at: clock.now())
        guard request.scope == current.scope, request.scope.kind == .global,
              lease.protectedFile.operation == request.operation, let previous = current.providerRegistry,
              let registryReader = reader as? any ProviderRegistryArtifactReader else {
            throw ConfigurationRepositoryFailure.unavailable(operation: context.operationID, scope: context.scope)
        }
        let bytes = try await registryReader.readProviderRegistryFile(lease)
        try lease.validate(request: request, at: clock.now())
        guard bytes.count == request.artifact.byteCount,
              Data(SHA256.hash(data: bytes)) == request.artifact.id.digest.digest.bytes else {
            throw ConfigurationRepositoryFailure.integrity(operation: context.operationID, scope: context.scope)
        }
        let parsed = try ProviderSettings.importRegistryJSON(bytes, existing: previous)
        let offline = SettingIdentity(id: try SettingID("SET-103"), scope: current.scope)
        let draft = try ConfigDraft(scope: current.scope, baseSnapshotID: current.id, context: context,
                                    changes: [.set(SettingValue(boolean: true), for: offline)], providerRegistry: parsed.snapshot)
        return (draft, parsed.coalescedIdenticalRows)
    }

    public func selectedProviderRegistryFile(_ scope: SettingScope) async throws -> ConfigurationRetainedReference? {
        guard scope.kind == .global else { throw ConfigurationRepositoryFailure.invalid(scope: scope.identity) }
        try await openStore(scope: scope.identity)
        let generations = try await currentGenerations(for: scope)
        let result = try await store.selectedProviderRegistryRetention(scope: scope.identity, generations: generations, schema: storeSchema)
        try await verifyCurrentGenerations(scope: scope, expected: generations, operation: nil)
        return result
    }

    private func currentGenerations(for scope: SettingScope) async throws -> ContextGenerations {
        do {
            let externallyObserved = try await generationsProvider(scope)
            let fenced = try await generationFence.currentGenerations(for: scope.identity)
            guard externallyObserved == fenced else {
                throw ConfigurationRepositoryFailure.stale(scope: scope.identity)
            }
            return fenced
        } catch let failure as Failure {
            throw failure
        } catch {
            throw ConfigurationRepositoryFailure.unavailable(scope: scope.identity)
        }
    }

    /// A frozen context is only a claim about the generation at decision time. Every asynchronous
    /// store boundary rechecks independently supplied authority before this repository publishes
    /// a snapshot or mutates durable state.
    private func verifyCurrentGenerations(
        scope: SettingScope,
        expected: ContextGenerations,
        operation: OperationID?
    ) async throws {
        guard try await currentGenerations(for: scope) == expected else {
            throw ConfigurationRepositoryFailure.stale(operation: operation, scope: scope.identity)
        }
    }

    private func openStore(scope: Scope, operation: OperationID? = nil) async throws {
        do {
            let readiness = try await store.open(storeSchema)
            switch readiness {
            case .ready:
                return
            case .locked(let failure), .unavailable(let failure), .corrupt(let failure):
                throw failure
            case .unsupportedSchema, .migrationRequired:
                throw ConfigurationRepositoryFailure.unavailable(
                    operation: operation,
                    scope: scope
                )
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw ConfigurationRepositoryFailure.unavailable(operation: operation, scope: scope)
        }
    }

    private func currentSnapshot(
        scope: SettingScope,
        generations: ContextGenerations,
        operation: OperationID
    ) async throws -> ConfigSnapshot {
        if let snapshot = try await store.readLatestConfiguration(
            scope: scope,
            generations: generations,
            schema: storeSchema
        ) {
            guard snapshot.scope == scope else {
                throw ConfigurationRepositoryFailure.integrity(
                    operation: operation,
                    scope: scope.identity
                )
            }
            try validateSnapshotIntegrity(snapshot, operation: operation)
            return snapshot
        }
        let snapshot = try emptySnapshot(scope: scope)
        try validateSnapshotIntegrity(snapshot, operation: operation)
        return snapshot
    }

    /// The private store checks persisted record integrity and generic snapshot shape. M02 also
    /// owns the complete setting registry, so validate every persisted family value before a
    /// snapshot can be returned to a consumer or used as a commit base.
    private func validateSnapshotIntegrity(_ snapshot: ConfigSnapshot, operation: OperationID?) throws {
        guard settingSchema.validateSnapshot(snapshot).isEmpty else {
            throw ConfigurationRepositoryFailure.integrity(operation: operation, scope: snapshot.scope.identity)
        }
    }

    private func emptySnapshot(scope: SettingScope) throws -> ConfigSnapshot {
        let id = ConfigSnapshotID(
            scope: scope.identity,
            schemaVersion: settingSchema.version,
            revision: ConfigurationRevision(rawValue: 0)
        )
        return try ConfigSnapshot(id: id, scope: scope, settings: [])
    }

    private func materialize(plan: ChangePlan, current: ConfigSnapshot) throws -> ConfigSnapshot {
        guard current.id == plan.baseSnapshotID else {
            throw ConfigurationRepositoryFailure.stale(
                operation: plan.validation.context.operationID,
                scope: plan.scope.identity
            )
        }
        if let launchState = plan.validation.applicationLaunchStateCandidate {
            guard plan.validation.changes.isEmpty, plan.providerRegistryCandidate == nil else {
                throw ConfigurationRepositoryFailure.invalid(
                    operation: plan.validation.context.operationID, scope: plan.scope.identity
                )
            }
            // The authorized P01 metadata update does not materialize preferences. It
            // preserves the committed scalar settings and provider registry exactly.
            return try ConfigSnapshot(
                id: plan.proposedSnapshotID, scope: plan.scope, settings: current.settings,
                compatibilityEntries: current.compatibilityEntries, applicationLaunchState: launchState,
                providerRegistry: current.providerRegistry
            )
        }
        var settings = current.settings
        for change in plan.validation.changes {
            guard let descriptor = settingSchema.registry.descriptor(for: change.identity.id),
                  descriptor.scopes.contains(plan.scope.kind),
                  descriptor.writer == .configuration else {
                throw ConfigurationRepositoryFailure.invalid(
                    operation: plan.validation.context.operationID,
                    scope: plan.scope.identity
                )
            }
            switch change.action {
            case .set(let value):
                let setting = ConfigurationSetting(
                    identity: SettingIdentity(id: descriptor.id, scope: plan.scope),
                    value: value,
                    businessOwner: descriptor.businessOwner
                )
                if let index = settings.firstIndex(where: { $0.identity.id == descriptor.id }) {
                    settings[index] = setting
                } else {
                    settings.append(setting)
                }
            case .reset:
                switch descriptor.effectiveDefault {
                case .absent:
                    settings.removeAll { $0.identity.id == descriptor.id }
                case .value(let value) where descriptor.materializesDefault(in: plan.scope.kind):
                    let setting = ConfigurationSetting(
                        identity: SettingIdentity(id: descriptor.id, scope: plan.scope),
                        value: value,
                        businessOwner: descriptor.businessOwner
                    )
                    if let index = settings.firstIndex(where: { $0.identity.id == descriptor.id }) {
                        settings[index] = setting
                    } else {
                        settings.append(setting)
                    }
                case .value:
                    settings.removeAll { $0.identity.id == descriptor.id }
                }
            }
        }
        for descriptor in settingSchema.registry.descriptors
            where descriptor.scopes.contains(plan.scope.kind)
                && descriptor.writer == .configuration
                && descriptor.materializesDefault(in: plan.scope.kind) {
            guard settings.first(where: { $0.identity.id == descriptor.id }) == nil else { continue }
            if case .value(let value) = descriptor.effectiveDefault {
                settings.append(ConfigurationSetting(
                    identity: SettingIdentity(id: descriptor.id, scope: plan.scope),
                    value: value,
                    businessOwner: descriptor.businessOwner
                ))
            }
        }
        return try ConfigSnapshot(
            id: plan.proposedSnapshotID,
            scope: plan.scope,
            settings: settings,
            compatibilityEntries: current.compatibilityEntries,
            applicationLaunchState: current.applicationLaunchState,
            providerRegistry: plan.providerRegistryCandidate ?? current.providerRegistry
        )
    }

    private func validatePlanAgainstSchema(
        _ plan: ChangePlan,
        current: ConfigSnapshot,
        generations: ContextGenerations
    ) throws {
        let draft: ConfigDraft
        do {
            draft = try ConfigDraft(
                scope: plan.scope,
                baseSnapshotID: plan.baseSnapshotID,
                context: plan.validation.context,
                changes: plan.validation.changes,
                providerRegistry: plan.providerRegistryCandidate,
                applicationLaunchState: plan.validation.applicationLaunchStateCandidate
            )
        } catch {
            throw ConfigurationRepositoryFailure.invalid(
                operation: plan.validation.context.operationID,
                scope: plan.scope.identity
            )
        }
        let candidate = try ConfigurationCandidate(draft: draft)
        let schemaValidation = try settingSchema.validate(
            candidate,
            against: current,
            expectedRevision: plan.baseSnapshotID.revision.rawValue,
            currentGenerations: generations,
            at: Date()
        )
        let planValidation = try draft.validate(
            against: current,
            definitions: definitions,
            expectedRevision: plan.baseSnapshotID.revision.rawValue,
            currentGenerations: generations,
            at: Date()
        )
        guard schemaValidation.isValid,
              planValidation.isValid,
              planValidation.proposedSnapshotID == plan.proposedSnapshotID,
              planValidation.effectiveChangeIDs == plan.validation.effectiveChangeIDs,
              planValidation.affectedOwners == plan.validation.affectedOwners,
              planValidation.effects == plan.validation.effects,
              planValidation.transitions == plan.validation.transitions,
              planValidation.requiresExplicitAuthorization == plan.validation.requiresExplicitAuthorization,
              let schemaSnapshot = schemaValidation.proposedSnapshot,
              let planSnapshot = try? materialize(plan: plan, current: current),
              schemaSnapshot.id == planSnapshot.id,
              schemaSnapshot.scope == planSnapshot.scope,
              planSnapshot.settings == (plan.validation.applicationLaunchStateCandidate == nil
                  ? schemaSnapshot.settings : current.settings),
              schemaSnapshot.compatibilityEntries == planSnapshot.compatibilityEntries,
              schemaSnapshot.applicationLaunchState == current.applicationLaunchState,
              planSnapshot.applicationLaunchState
                == (plan.validation.applicationLaunchStateCandidate ?? current.applicationLaunchState) else {
            throw ConfigurationRepositoryFailure.invalid(
                operation: plan.validation.context.operationID,
                scope: plan.scope.identity
            )
        }
    }

    private func validateRequestDeadline(_ context: FrozenContext, scope: SettingScope) throws {
        guard !Task.isCancelled else {
            throw ConfigurationRepositoryFailure.cancelled(
                operation: context.operationID,
                scope: scope.identity
            )
        }
        guard !context.isExpired(at: Date()) else {
            throw ConfigurationRepositoryFailure.expired(
                operation: context.operationID,
                scope: scope.identity
            )
        }
    }
}

/// Only the digest is saved. Include the normalized edits and exact decision and import
/// identities so a changed request cannot reuse a receipt for the same snapshot revision.
private struct ConfigurationCommitRequest: Encodable {
    private struct Artifact: Encodable {
        let id: ArtifactID
        let byteCount: UInt64
        let manifestID: ManifestID?
        let storageReferenceID: UUID
        let registryFileName: String?
        let coalescedRegistryRows: Int?
    }

    private struct Authorization: Encodable {
        let decisionID: DecisionID
        let attemptID: AttemptID
        let expiresAt: Date
    }

    private struct RegistryIdentity: Encodable {
        struct Entry: Encodable {
            let id: UUID
            let name: String
            let endpoint: String
            let isHidden: Bool
        }
        let entries: [Entry]
    }

    let formatVersion = 1
    let planID: UUID
    let candidate: ConfigurationCandidate
    let applicationLaunchState: M01LaunchState?
    let proposedSnapshotID: ConfigSnapshotID
    private let providerRegistry: RegistryIdentity?
    private let artifact: Artifact?
    private let authorization: Authorization?
    let affectedOwners: [String]
    let effects: [String]
    let transitions: [String]
    let requiresExplicitAuthorization: Bool

    init(_ plan: ChangePlan) throws {
        let validation = plan.validation
        planID = plan.id
        candidate = try ConfigurationCandidate(draft: ConfigDraft(
            scope: plan.scope, baseSnapshotID: plan.baseSnapshotID, context: validation.context,
            changes: validation.changes.sorted { $0.identity.id.rawValue < $1.identity.id.rawValue },
            providerRegistry: plan.providerRegistryCandidate,
            applicationLaunchState: validation.applicationLaunchStateCandidate
        ))
        applicationLaunchState = validation.applicationLaunchStateCandidate
        proposedSnapshotID = plan.proposedSnapshotID
        providerRegistry = plan.providerRegistryCandidate.map { snapshot in
            RegistryIdentity(entries: snapshot.entries.map {
                RegistryIdentity.Entry(
                    id: $0.id, name: $0.name,
                    endpoint: $0.endpoint.canonicalASCII,
                    isHidden: $0.isHidden
                )
            })
        }
        artifact = plan.importCandidate.map {
            let ref = $0.artifact
            return Artifact(id: ref.id, byteCount: ref.byteCount, manifestID: ref.manifestID,
                            storageReferenceID: ref.storageReferenceID, registryFileName: $0.registryFileName,
                            coalescedRegistryRows: $0.coalescedRegistryRows)
        }
        authorization = plan.authorization.map {
            Authorization(decisionID: $0.decisionID, attemptID: $0.attemptID, expiresAt: $0.expiresAt)
        }
        affectedOwners = validation.affectedOwners.map(\.rawValue).sorted()
        effects = validation.effects.map(\.rawValue).sorted()
        transitions = validation.transitions.map(\.rawValue).sorted()
        requiresExplicitAuthorization = validation.requiresExplicitAuthorization
    }

    func digest() throws -> String {
        PrivatePersistenceKey.fingerprint(try PrivatePersistenceKey.encode(self))
    }
}

private struct ConfigurationRepositorySystemClock: MonotonicClock {
    func now() -> MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }
}

private enum ConfigurationRepositoryFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .configuration,
        phase: FailurePhase = .validating,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        operation: OperationID? = nil,
        scope: Scope? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: phase,
                retry: retry,
                effectCertainty: certainty,
                recoveryAction: recovery
            ),
            operationID: operation,
            scope: scope
        )
    }

    static func invalid(operation: OperationID? = nil, scope: Scope? = nil) -> Failure {
        make(.invalidInput, operation: operation, scope: scope)
    }

    static func stale(operation: OperationID? = nil, scope: Scope? = nil) -> Failure {
        make(.staleGeneration, retry: .newAttempt, recovery: .repairConfiguration, operation: operation, scope: scope)
    }

    static func unavailable(operation: OperationID? = nil, scope: Scope? = nil) -> Failure {
        make(.unavailable, retry: .safeRead, recovery: .repairConfiguration, operation: operation, scope: scope)
    }

    static func integrity(operation: OperationID? = nil, scope: Scope? = nil) -> Failure {
        make(.integrityFailure, recovery: .repairConfiguration, operation: operation, scope: scope)
    }

    static func expired(operation: OperationID? = nil, scope: Scope? = nil) -> Failure {
        make(
            .deadlineExceeded,
            domain: .cancellation,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func cancelled(operation: OperationID? = nil, scope: Scope? = nil) -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            certainty: .cancelled,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func unknownAfterAuthorityChange(operation: OperationID? = nil, scope: Scope? = nil) -> Failure {
        make(
            .unknownOutcome,
            phase: .committing,
            certainty: .unknown,
            retry: .afterReconciliation,
            recovery: .reconcileEffect,
            operation: operation,
            scope: scope
        )
    }
}
