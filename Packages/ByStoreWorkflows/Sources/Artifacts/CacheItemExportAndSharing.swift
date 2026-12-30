import ByStoreDomain

/// The M08 cache shares one completely inspected resource under a live M17 lease.
/// Its private identity resources and cleanup authority stay with their respective owners.
public actor CacheItemExportAndSharing {
    public struct Member: Sendable, CustomDebugStringConvertible {
        public enum Classification: Sendable { case applicationPayload, identity, privateKey, unclassified }

        public let path: String
        public let classification: Classification

        public init(path: String, classification: Classification) {
            self.path = path
            self.classification = classification
        }

        fileprivate var mayShare: Bool {
            let name = path.split(separator: "/").last?.lowercased() ?? ""
            return classification == .applicationPayload && name != "altcertificate.der"
                && !name.hasSuffix(".p12") && !name.hasSuffix(".pfx")
        }

        public var debugDescription: String { "CacheItemExportAndSharing.Member(<redacted>)" }
    }

    /// The inspector enumerates the complete selected representation while borrowing
    /// the exact lease. Unclassified entries are refused along with known key material.
    public struct Readback: Sendable, CustomDebugStringConvertible {
        public let lease: ArtifactLease
        public let format: PackageFormat
        public let deliveredDigest: SHA256Digest
        public let entryCount: UInt64
        public let members: [Member]

        public init(lease: ArtifactLease, format: PackageFormat, deliveredDigest: SHA256Digest,
                    entryCount: UInt64, members: [Member]) {
            self.lease = lease
            self.format = format
            self.deliveredDigest = deliveredDigest
            self.entryCount = entryCount
            self.members = members
        }

        public var debugDescription: String { "CacheItemExportAndSharing.Readback(<redacted>)" }
    }

    /// Reopens the selected file at the expected cache revision and retains it for this
    /// operation. The original acquisition attempt does not authorize a new handoff.
    public typealias Retain = @Sendable (ProtectedFileReference, StoreRevision, OperationIdentity, MonotonicDeadline)
        async throws -> ArtifactLease
    public typealias Inspect = @Sendable (ArtifactLease, PackageFormat) async throws -> Readback
    public typealias Release = @Sendable (ArtifactLease) async -> Void

    private let clock: any MonotonicClock
    private let current: LocalSigningAndNestedCode.CurrentContext
    private let retain: Retain
    private let inspect: Inspect
    private let release: Release
    private let handoff: IpaRepackagingAndExport.Handoff
    private let maintenance: CacheMaintenance
    private var sharing = false

    public init(clock: any MonotonicClock, current: @escaping LocalSigningAndNestedCode.CurrentContext,
                retain: @escaping Retain, inspect: @escaping Inspect, release: @escaping Release,
                handoff: @escaping IpaRepackagingAndExport.Handoff, maintenance: CacheMaintenance) {
        self.clock = clock
        self.current = current
        self.retain = retain
        self.inspect = inspect
        self.release = release
        self.handoff = handoff
        self.maintenance = maintenance
    }

    public func share(_ key: RecoveryResourceKey, from snapshot: CacheMaintenanceSnapshot, operation: OperationIdentity,
                      context: FrozenContext, policy: ArtifactExportPolicy, effect: EffectID) async throws -> EffectReceipt {
        guard operation.operationID == context.operationID,
              snapshot.revision.scope.installationID == context.scope.installationID,
              let selected = cacheItem(key, in: snapshot),
              selected.storage.generation == .current, selected.storage.state == .promoted,
              case .file(let file) = selected.storage.resource.reference, file.owner == .artifacts,
              file.scope == context.scope, file.generations == context.generations else {
            throw failure(.staleGeneration, operation: operation, context: context)
        }
        guard !sharing else { throw failure(.unavailable, operation: operation, context: context) }
        sharing = true
        defer { sharing = false }
        try await requireCurrent(operation, context: context, policy: policy)

        let lease: ArtifactLease
        do {
            lease = try await retain(file, snapshot.revision, operation, policy.deadline)
        } catch {
            throw normalize(error, operation: operation, context: context)
        }
        guard lease.operation == operation, lease.scope == context.scope, lease.generations == context.generations else {
            // An unrelated lease must remain with its owner.
            throw failure(.integrityFailure, operation: operation, context: context)
        }

        var handedOff = false
        do {
            guard lease.artifact.storageReferenceID == file.id, lease.artifact.id.digest.digest == file.digest,
                  lease.artifact.byteCount == file.byteCount, lease.deadline.instant <= policy.deadline.instant else {
                throw failure(.integrityFailure, operation: operation, context: context)
            }
            try await requireCurrent(operation, context: context, policy: policy, lease: lease)
            let inspected = try await inspect(lease, policy.format)
            try await requireCurrent(operation, context: context, policy: policy, lease: lease)
            guard inspected.lease == lease, inspected.format == policy.format,
                  (1...ArchivePolicy.maximumEntries).contains(inspected.entryCount),
                  inspected.entryCount == UInt64(inspected.members.count),
                  inspected.members.allSatisfy({ !$0.path.isEmpty && UInt64($0.path.utf8.count) <= ArchivePolicy.maximumPathUTF8Bytes }),
                  Set(inspected.members.map(\.path)).count == inspected.members.count,
                  policy.format != .ipa || inspected.deliveredDigest == file.digest else {
                throw failure(.integrityFailure, operation: operation, context: context)
            }
            guard inspected.members.allSatisfy(\.mayShare) else {
                throw failure(.userRejected, operation: operation, context: context)
            }
            handedOff = true
            let receipt = try await handoff(lease, policy, effect)
            try await requireCurrent(operation, context: context, policy: policy, lease: lease)
            guard receipt.confirmsArtifactHandoff(lease, effect: effect, digest: inspected.deliveredDigest) else {
                throw failure(.unknownOutcome, operation: operation, context: context)
            }
            await release(lease)
            return receipt
        } catch {
            if handedOff {
                // A dispatched effect retains its journal hold and the exact lease for
                // owner reconciliation. Cleanup and replay are separate owner operations.
                throw failure(.unknownOutcome, operation: operation, context: context)
            }
            await Task.detached { [release] in await release(lease) }.value
            throw normalize(error, operation: operation, context: context)
        }
    }

    /// An explicit item selection uses the same revision and pin rules as cache
    /// maintenance. The returned plan can later be executed or reconciled by M17.
    public nonisolated func prepareDeletion(_ key: RecoveryResourceKey, from snapshot: CacheMaintenanceSnapshot)
        throws -> CacheMaintenancePlan {
        guard cacheItem(key, in: snapshot) != nil else {
            throw Failure(classification: .init(domain: .authorization, code: .userRejected, phase: .validating,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: snapshot.revision.scope)
        }
        return try maintenance.prepare(.deleteItem(key), from: snapshot)
    }

    private nonisolated func cacheItem(_ key: RecoveryResourceKey, in snapshot: CacheMaintenanceSnapshot)
        -> CacheMaintenanceEntry? {
        snapshot.entries.first {
            $0.storage.resource.key == key && ($0.category == .originals || $0.category == .resigned)
        }
    }

    private func requireCurrent(_ operation: OperationIdentity, context: FrozenContext, policy: ArtifactExportPolicy,
                                lease: ArtifactLease? = nil) async throws {
        try validate(policy, operation: operation, context: context)
        let observed: FrozenContext
        do {
            observed = try await current(operation)
        } catch {
            throw normalize(error, operation: operation, context: context)
        }
        try validate(policy, operation: operation, context: context)
        try lease?.validate(operation: operation, scope: context.scope, generations: context.generations, at: clock.now())
        guard observed == context else { throw failure(.staleGeneration, operation: operation, context: context) }
    }

    private func validate(_ policy: ArtifactExportPolicy, operation: OperationIdentity, context: FrozenContext) throws {
        do {
            try policy.validate(at: clock.now())
        } catch let refusal as Failure {
            throw Failure(classification: refusal.classification, operationID: operation.operationID,
                attemptID: operation.attemptID, scope: context.scope, backendCode: refusal.backendCode)
        }
    }

    private func normalize(_ error: any Error, operation: OperationIdentity, context: FrozenContext) -> Failure {
        if let result = error as? Failure { return result }
        return failure(error is CancellationError ? .cancelled : .persistenceFailure, operation: operation, context: context)
    }

    private func failure(_ code: FailureCode, operation: OperationIdentity, context: FrozenContext) -> Failure {
        let requiresRecovery = code == .unknownOutcome
        let domain: FailureDomain = code == .userRejected ? .authorization : code == .cancelled ? .cancellation : .artifact
        return Failure(classification: .init(domain: domain, code: code, phase: .transferring,
            retry: requiresRecovery ? .afterReconciliation : .never,
            effectCertainty: requiresRecovery ? .unknown : code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: requiresRecovery ? .reconcileEffect : .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: context.scope)
    }
}
