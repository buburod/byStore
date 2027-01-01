import ByStoreDomain
import Foundation

/// M11 prepares through the shared full pipeline. M17 commits the private handoff
/// and exact holds before M01 suspends and M10 replaces the running application.
public actor SelfInstallAndSelfUpdate {
    public struct Launch: Hashable, Sendable, CustomDebugStringConvertible {
        public let incarnation: UUID
        public let application: InstalledApplicationKey
        public let bundleLocation: SHA256Digest
        /// M17's current physical store/vault/files binding, independent of the app bundle path.
        public let storageBinding: SHA256Digest
        public init(incarnation: UUID, application: InstalledApplicationKey,
                    bundleLocation: SHA256Digest, storageBinding: SHA256Digest) {
            self.incarnation = incarnation
            self.application = application
            self.bundleLocation = bundleLocation
            self.storageBinding = storageBinding
        }
        public var debugDescription: String { "SelfReplacement.Launch(<redacted>)" }
    }

    public struct Request: Sendable, CustomDebugStringConvertible {
        public let installation: FullInstallation.Request
        public let prior: InstalledApplicationRecord?
        public let launch: Launch
        public init(installation: FullInstallation.Request, prior: InstalledApplicationRecord?, launch: Launch) throws {
            guard installation.target == launch.application,
                  installation.command == .selfUpdate || installation.command == .install else {
                throw selfFailure(.staleGeneration, installation.identity, installation.selection.scope)
            }
            if installation.command == .selfUpdate {
                guard let prior, prior.scope == installation.selection.scope, prior.key == launch.application,
                      prior.artifactID != nil, prior.manifestID != nil,
                      installation.selection.selectedApplications == [.installed(id: prior.installedApplicationID,
                        key: prior.key, revision: prior.revision)] else {
                    throw selfFailure(.staleGeneration, installation.identity, installation.selection.scope)
                }
            } else if prior != nil {
                throw selfFailure(.staleGeneration, installation.identity, installation.selection.scope)
            }
            self.installation = installation
            self.prior = prior
            self.launch = launch
        }
        public var debugDescription: String { "SelfReplacement.Request(<redacted>)" }
    }

    /// Owner-read physical references. Other owners retain their original scope, generation
    /// and creation identity; an M11 operation hold does not transfer their ownership.
    public struct References: Hashable, Sendable, CustomDebugStringConvertible {
        public let original: RecoveryResource
        public let replacement: RecoveryResource
        public let rollback: RecoveryResource?
        public let key: RecoveryResource
        public let profiles: [RecoveryResource]
        public let store: StoreRevision
        public init(original: RecoveryResource, replacement: RecoveryResource, rollback: RecoveryResource?,
                    key: RecoveryResource, profiles: [RecoveryResource], store: StoreRevision) {
            self.original = original
            self.replacement = replacement
            self.rollback = rollback
            self.key = key
            self.profiles = profiles
            self.store = store
        }
        public var debugDescription: String { "SelfReplacement.References(<redacted>)" }
    }

    public struct Profile: Hashable, Sendable, CustomDebugStringConvertible {
        public let path: BundleRelativePath
        public let id: ProfileID
        public let uuid: UUID
        public init(path: BundleRelativePath, id: ProfileID, uuid: UUID) {
            self.path = path; self.id = id; self.uuid = uuid
        }
        public var debugDescription: String { "SelfReplacement.Profile(<redacted>)" }
    }

    /// Versioned private metadata. Serialization belongs to the existing M17 private-file
    /// adapter. These references are not live signing, device, storage or cleanup authority.
    public struct Handoff: Hashable, Sendable, CustomDebugStringConvertible {
        public let version: UInt8
        public let operation: OperationIdentity
        public let scope: Scope
        public let generations: ContextGenerations
        public let planVersion: OperationPlanVersion
        public let basedOnJournalRevision: EventSequence
        public let prior: InstalledApplicationRecord?
        public let original: ArtifactRef
        public let manifest: ManifestID
        public let replacement: ArtifactRef
        public let signer: InstalledSignerReference
        public let profiles: [Profile]
        public let targetVersion: DeviceVersionTarget
        public let launch: Launch
        public let references: References

        public init(version: UInt8 = 1, operation: OperationIdentity, scope: Scope, generations: ContextGenerations,
                    planVersion: OperationPlanVersion, basedOnJournalRevision: EventSequence,
                    prior: InstalledApplicationRecord?, original: ArtifactRef, manifest: ManifestID, replacement: ArtifactRef,
                    signer: InstalledSignerReference, profiles: [Profile], targetVersion: DeviceVersionTarget,
                    launch: Launch, references: References) throws {
            guard version == 1, scope.appID == .installed(launch.application), scope.deviceID == launch.application.deviceID,
                  basedOnJournalRevision.rawValue > 0, !profiles.isEmpty, profiles.count <= BundleManifest.maximumTargets,
                  Set(profiles.map(\.path)).count == profiles.count,
                  references.profiles.count == Set(profiles.map(\.id)).count,
                  references.store.scope == (try? Scope(installationID: scope.installationID)),
                  references.store.generations == ContextGenerations(), references.store.value > 0,
                  prior.map({ $0.scope == scope && $0.key == launch.application }) ?? true else {
                throw selfFailure(.invalidInput, operation, scope)
            }
            self.version = version; self.operation = operation; self.scope = scope; self.generations = generations
            self.planVersion = planVersion; self.basedOnJournalRevision = basedOnJournalRevision; self.prior = prior
            self.original = original; self.manifest = manifest; self.replacement = replacement
            self.signer = signer; self.profiles = profiles.sorted { $0.path.rawValue < $1.path.rawValue }
            self.targetVersion = targetVersion; self.launch = launch; self.references = references
            try validateReferences()
        }

        public var retainedResources: [RecoveryResource] {
            var result: [RecoveryResource] = []
            for resource in [references.original, references.replacement, references.key] + references.profiles
                + [references.rollback].compactMap({ $0 }) {
                if !result.contains(resource) { result.append(resource) }
            }
            return result
        }

        private func validateReferences() throws {
            func matches(_ resource: RecoveryResource, _ artifact: ArtifactRef) -> Bool {
                guard resource.key.partition.family == .artifactFiles,
                      case .file(let file) = resource.reference else { return false }
                return file.scope == scope && file.generations == generations && file.revision > 1
                    && file.id == artifact.storageReferenceID && file.digest == artifact.id.digest.digest
                    && file.byteCount == artifact.byteCount
            }
            guard matches(references.original, original), matches(references.replacement, replacement),
                  references.key.key.partition.family == .signingKeys,
                  case .vault(let key, _) = references.key.reference,
                  key.scope.installationID == scope.installationID,
                  key.scope.accountID.map({ $0 == scope.accountID }) ?? true,
                  key.scope.teamID.map({ $0 == scope.teamID }) ?? true,
                  key.scope.accountID == nil || key.generations.account == generations.account,
                  key.scope.teamID == nil || key.generations.team == generations.team,
                  references.profiles.allSatisfy({ resource in
                      guard resource.key.partition.family == .provisioningFiles,
                            case .file(let file) = resource.reference else { return false }
                      return file.scope.installationID == scope.installationID && file.revision > 1
                          && profiles.contains { $0.id.digest == file.digest }
                  }),
                  Set(references.profiles.compactMap { resource -> SHA256Digest? in
                      guard case .file(let file) = resource.reference else { return nil }; return file.digest
                  }) == Set(profiles.map { $0.id.digest }),
                  Set(references.profiles.map { $0.key }).count == references.profiles.count,
                  Set(retainedResources.map(\.key)).count == retainedResources.count,
                  retainedResources.count < 128 else { throw selfFailure(.integrityFailure, operation, scope) }
            if let prior {
                guard let rollback = references.rollback, case .file(let file) = rollback.reference,
                      rollback.key.partition.family == .artifactFiles,
                      prior.artifactID?.digest.digest == file.digest,
                      file.scope == scope, file.revision > 1 else {
                    throw selfFailure(.unavailable, operation, scope)
                }
            } else if references.rollback != nil { throw selfFailure(.invalidInput, operation, scope) }
        }
        /// M11's exact holder mapping for the existing M17 journal CAS. Private file
        /// promotion precedes this binding; a read or delivery acknowledgement cannot clear it.
        public func binding(file: RecoveryResource, before: OperationSnapshot, event: OperationEvent,
                            after: OperationSnapshot) throws -> JournalRecoveryMetadata {
            _ = try Stored(handoff: self, file: file, boundRevision: after.revision,
                           snapshot: after, record: prior)
            guard before.revision == basedOnJournalRevision, before.plan == after.plan,
                  before.effects == after.effects, before.state == .running,
                  before.executionMode == .normal, after.state == .running,
                  after.executionMode == .normal, !before.cancellationRequested,
                  try OperationReducer().reduce(before, event) == after else {
                throw selfFailure(.staleGeneration, operation, scope)
            }
            let resources = retainedResources + [file]
            let holds = try resources.map {
                try RecoveryOutboxHold(resource: $0, owner: .appManagement, operation: operation,
                    scope: scope, generations: generations, eventRevision: after.revision,
                    consumer: .diagnostics, delivery: .awaitingAcknowledgement)
            }
            return try JournalRecoveryMetadata(operationResources: .replace(resources), eventResources: .holds(holds))
        }
        public var debugDescription: String { "SelfReplacement.Handoff(<redacted>)" }
    }

    public struct Stored: Sendable, CustomDebugStringConvertible {
        public let handoff: Handoff
        public let file: RecoveryResource
        public let boundRevision: EventSequence
        public let snapshot: OperationSnapshot
        public let record: InstalledApplicationRecord?
        public init(handoff: Handoff, file: RecoveryResource, boundRevision: EventSequence,
                    snapshot: OperationSnapshot, record: InstalledApplicationRecord?) throws {
            guard file.key.partition.family == .selfUpdateHandoff,
                  case .file(let physical) = file.reference, physical.owner == .appManagement,
                  physical.operation == handoff.operation, physical.scope == handoff.scope,
                  physical.generations == handoff.generations, physical.revision > 1,
                  boundRevision == (try? handoff.basedOnJournalRevision.successor()),
                  snapshot.operationID == handoff.operation.operationID, snapshot.attemptID == handoff.operation.attemptID,
                  snapshot.plan.version == handoff.planVersion, snapshot.scope == handoff.scope,
                  snapshot.generations == handoff.generations, snapshot.revision.rawValue >= boundRevision.rawValue else {
                throw selfFailure(.staleGeneration, handoff.operation, handoff.scope)
            }
            self.handoff = handoff; self.file = file; self.boundRevision = boundRevision
            self.snapshot = snapshot; self.record = record
        }
        public var resources: [RecoveryResource] { handoff.retainedResources + [file] }
        public var debugDescription: String { "SelfReplacement.Stored(<redacted>)" }
    }

    public enum Read: Sendable {
        case stored(Stored)
        case incomplete(RecoveryInventoryIssue)
    }
    public enum Result: Sendable, CustomDebugStringConvertible {
        case pending(Stored?, FullInstallation.Result)
        public var debugDescription: String { "SelfReplacement.Result(<redacted>)" }
    }
    public enum Reconciliation: Sendable, CustomDebugStringConvertible {
        case awaitingNewLaunch(Stored)
        case previousInstallation(Stored)
        case reconciled(Stored, JournalReceipt)
        case incomplete(RecoveryInventoryIssue)
        public var debugDescription: String { "SelfReplacement.Reconciliation(<redacted>)" }
    }

    public typealias ReadReferences = @Sendable (Request, FullInstallation.Resources) async throws -> References
    /// Promote the private handoff file and atomically attach operation/event holds in the
    /// existing journal CAS. A lost receipt is resolved by exact readback, never another install.
    public typealias Persist = @Sendable (Handoff, OperationSnapshot) async throws -> Stored
    public typealias ReadHandoff = @Sendable (OperationIdentity, Scope, MonotonicDeadline) async throws -> Read
    public typealias Observe = @Sendable (Stored, Launch, MonotonicDeadline) async throws -> InstallationProxyCompletion.Readback
    /// Existing M11/M17 authorized, observation-only recovery. No dispatch or cleanup authority.
    public typealias Commit = @Sendable (Stored, InstallationProxyCompletion.Readback, Launch, MonotonicDeadline) async throws -> JournalReceipt

    private let pipeline: FullInstallation
    private let currentLaunch: @Sendable () async throws -> Launch
    private let references: ReadReferences
    private let persist: Persist
    private let read: ReadHandoff
    private let suspend: @Sendable (Stored) async throws -> Void
    private let observe: Observe
    private let commit: Commit
    private let clock: any MonotonicClock
    private var stored: Stored?

    public init(pipeline: FullInstallation, currentLaunch: @escaping @Sendable () async throws -> Launch,
                references: @escaping ReadReferences, persist: @escaping Persist, read: @escaping ReadHandoff,
                suspend: @escaping @Sendable (Stored) async throws -> Void,
                observe: @escaping Observe, commit: @escaping Commit, clock: any MonotonicClock) {
        self.pipeline = pipeline; self.currentLaunch = currentLaunch; self.references = references
        self.persist = persist; self.read = read; self.suspend = suspend
        self.observe = observe; self.commit = commit; self.clock = clock
    }

    public func execute(_ request: Request) async throws -> Result {
        do { return try await executeChecked(request) }
        catch { throw normalized(error, request.installation.identity, request.installation.selection.scope) }
    }

    private func executeChecked(_ request: Request) async throws -> Result {
        try check(request.installation.identity, request.installation.selection.scope, request.installation.operation.deadline)
        guard try await currentLaunch() == request.launch else {
            throw selfFailure(.staleGeneration, request.installation.identity, request.installation.selection.scope)
        }
        try check(request.installation.identity, request.installation.selection.scope, request.installation.operation.deadline)
        let outcome = try await pipeline.executeForSelfReplacement(request.installation) { [self] root, resources in
            try await bind(request, root: root, resources: resources)
        }
        // Even a native completion cannot publish success in the old process.
        guard case .recoveryRequired = outcome else {
            throw selfFailure(.integrityFailure, request.installation.identity, request.installation.selection.scope)
        }
        return .pending(stored, outcome)
    }

    private func bind(_ request: Request, root: FullInstallation.Request, resources: FullInstallation.Resources) async throws -> OperationSnapshot {
        try check(root.identity, root.selection.scope, root.operation.deadline)
        guard root.identity == request.installation.identity, try await currentLaunch() == request.launch,
              let original = resources.original, let manifest = resources.manifest,
              let prepared = resources.prepared, let signed = resources.signed,
              let package = resources.packaged, let transfer = resources.transfer,
              let profiles = prepared.plan.profileSet else {
            throw selfFailure(.staleGeneration, root.identity, root.selection.scope)
        }
        let references = try await references(request, resources)
        try check(root.identity, root.selection.scope, root.operation.deadline)
        guard case .vault(let key, _) = references.key.reference, key == prepared.identity.keyReference else {
            throw selfFailure(.staleGeneration, root.identity, root.selection.scope)
        }
        let handoff = try Handoff(operation: root.identity, scope: root.selection.scope, generations: root.selection.generations,
            planVersion: root.operation.version, basedOnJournalRevision: transfer.journal.revision, prior: request.prior,
            original: original.artifact, manifest: manifest.id, replacement: FullInstallation.payload(package).artifact,
            signer: .init(identityID: prepared.identity.selection.identityID, signingKey: prepared.identity.selection.signingKey),
            profiles: profiles.assignments.map { .init(path: $0.targetPath, id: $0.profile.profileID, uuid: $0.profile.profileUUID) },
            targetVersion: prepared.version, launch: request.launch, references: references)
        guard signed.certificateID == handoff.signer.signingKey.certificateID else {
            throw selfFailure(.integrityFailure, root.identity, root.selection.scope)
        }
        let receipt = try await persist(handoff, transfer.journal)
        guard receipt.handoff == handoff, receipt.snapshot.effects == transfer.journal.effects else {
            throw selfFailure(.staleGeneration, root.identity, root.selection.scope)
        }
        stored = receipt
        try check(root.identity, root.selection.scope, root.operation.deadline)
        guard case .stored(let readback) = try await read(root.identity, root.selection.scope, root.operation.deadline),
              readback.handoff == handoff, readback.file == receipt.file,
              readback.boundRevision == receipt.boundRevision, readback.snapshot == receipt.snapshot,
              try await currentLaunch() == request.launch else {
            throw selfFailure(.integrityFailure, root.identity, root.selection.scope)
        }
        try await suspend(receipt)
        try check(root.identity, root.selection.scope, root.operation.deadline)
        guard try await currentLaunch() == request.launch else {
            throw selfFailure(.staleGeneration, root.identity, root.selection.scope)
        }
        return receipt.snapshot
    }

    public func reconcile(_ operation: OperationIdentity, scope: Scope, deadline: MonotonicDeadline) async throws -> Reconciliation {
        do { return try await reconcileChecked(operation, scope: scope, deadline: deadline) }
        catch { throw normalized(error, operation, scope) }
    }

    private func reconcileChecked(_ operation: OperationIdentity, scope: Scope, deadline: MonotonicDeadline) async throws -> Reconciliation {
        try check(operation, scope, deadline)
        let found = try await read(operation, scope, deadline)
        try check(operation, scope, deadline)
        guard case .stored(let stored) = found else {
            if case .incomplete(let issue) = found { return .incomplete(issue) }
            throw selfFailure(.unavailable, operation, scope)
        }
        let h = stored.handoff
        guard h.operation == operation, h.scope == scope else { throw selfFailure(.staleGeneration, operation, scope) }
        let launch = try await currentLaunch()
        try check(operation, scope, deadline)
        guard launch.application == h.launch.application, launch.storageBinding == h.launch.storageBinding else {
            throw selfFailure(.staleGeneration, operation, scope)
        }
        guard launch.incarnation != h.launch.incarnation else { return .awaitingNewLaunch(stored) }
        let observed = try await observe(stored, launch, deadline)
        try check(operation, scope, deadline)
        guard try await currentLaunch() == launch,
              observed.installed.operationID == operation.operationID, observed.installed.scope == scope,
              observed.installed.generations == h.generations,
              observed.installed.presence == .present, let record = observed.installed.currentRecord,
              record.key == launch.application,
              observed.installed.evidence.level == .independentlyObserved || observed.installed.evidence.level == .cryptographicallyVerified else {
            throw selfFailure(.integrityFailure, operation, scope)
        }
        if let prior = h.prior, record == prior { return .previousInstallation(stored) }
        guard record.artifactID == h.original.id, record.manifestID == h.manifest,
              record.signer == h.signer, record.version == h.targetVersion.version, record.build == h.targetVersion.build,
              Set(record.profileBindings.map { Profile(path: $0.target.path, id: $0.profileID, uuid: $0.profileUUID) }) == Set(h.profiles),
              record.installedApplicationID == h.prior?.installedApplicationID || h.prior == nil,
              observed.observation.evidence.expectedDigest == h.replacement.id.digest.digest,
              observed.observation.evidence.actualDigest == h.replacement.id.digest.digest else {
            throw selfFailure(.integrityFailure, operation, scope)
        }
        let receipt = try await commit(stored, observed, launch, deadline)
        try check(operation, scope, deadline)
        guard try await currentLaunch() == launch,
              case .outcomeCommitted(let event, let state) = receipt.outcome,
              event.operationID == operation.operationID, event.attemptID == operation.attemptID,
              event.terminalSnapshot?.state == .succeeded, state == observed.installed,
              case .stored(let current) = try await read(operation, scope, deadline),
              current.handoff == h, current.file == stored.file, current.boundRevision == stored.boundRevision,
              current.snapshot == event.terminalSnapshot, current.record == record else {
            throw selfFailure(.unknownOutcome, operation, scope)
        }
        // Neither successful reconciliation nor consumer acknowledgement releases owner holds.
        return .reconciled(current, receipt)
    }

    private func normalized(_ error: any Error, _ operation: OperationIdentity, _ scope: Scope) -> Failure {
        let value = Failure.normalized(error, as: selfFailure(.backendFailure, operation, scope).classification)
        return Failure(classification: value.classification, operationID: operation.operationID,
            attemptID: operation.attemptID, scope: scope, backendCode: value.backendCode)
    }

    private func check(_ operation: OperationIdentity, _ scope: Scope, _ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw selfFailure(.cancelled, operation, scope) }
        guard !deadline.isExpired(at: clock.now()) else { throw selfFailure(.deadlineExceeded, operation, scope) }
    }
}

private func selfFailure(_ code: FailureCode, _ operation: OperationIdentity, _ scope: Scope) -> Failure {
    Failure(classification: .init(domain: code == .cancelled ? .cancellation : .application, code: code,
        phase: .observing, retry: .afterReconciliation, effectCertainty: code == .cancelled ? .cancelled : .unknown,
        recoveryAction: .reconcileEffect), operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
}
