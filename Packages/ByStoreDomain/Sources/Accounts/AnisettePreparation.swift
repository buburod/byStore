import Foundation

/// Selection is intent only. M04 verifies the saved row and its exact ProviderID mapping.
public enum AnisetteSelection: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case remote(rowID: UUID, providerID: ProviderID)
    case local(providerID: ProviderID)

    public var providerID: ProviderID {
        switch self {
        case .remote(_, let id), .local(let id): id
        }
    }

    public var mode: AnisetteProviderMode {
        switch self {
        case .remote: .remote
        case .local: .local
        }
    }

    public var description: String { "AnisetteSelection(\(mode.rawValue), <redacted>)" }
    public var debugDescription: String { description }
}

public enum ProviderAvailability: Hashable, Sendable {
    case unknown, unavailable, available
}

public enum ProviderRequirementStatus: Hashable, Sendable {
    case unknown, missing, denied, verified
}

/// The local capability is always part of M04's contract. This is a report about its
/// current implementation and gates for one selection, not an execution credential.
public struct LocalAnisetteCapability: Hashable, Sendable {
    public let implementation: ProviderRequirementStatus
    public let technicalQualification: ProviderRequirementStatus
    public let rights: ProviderRequirementStatus
    public let executionGates: ProviderRequirementStatus
    public let ownerAuthorization: ProviderRequirementStatus

    public init(
        implementation: ProviderRequirementStatus,
        technicalQualification: ProviderRequirementStatus,
        rights: ProviderRequirementStatus,
        executionGates: ProviderRequirementStatus,
        ownerAuthorization: ProviderRequirementStatus
    ) {
        self.implementation = implementation
        self.technicalQualification = technicalQualification
        self.rights = rights
        self.executionGates = executionGates
        self.ownerAuthorization = ownerAuthorization
    }

    public static let unknown = Self(
        implementation: .unknown, technicalQualification: .unknown, rights: .unknown,
        executionGates: .unknown, ownerAuthorization: .unknown
    )

    public var isEligible: Bool {
        implementation == .verified && technicalQualification == .verified && rights == .verified
            && executionGates == .verified && ownerAuthorization == .verified
    }
}

/// A report from the composed M04 runtime. Its revision orders facts for the same
/// installation and account/attempt across provider switches. Availability here is advisory.
public struct ProviderRuntimeStatus: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: ProviderScope
    public let revision: ProviderStateRevision
    public let generations: ContextGenerations
    public let selection: AnisetteSelection
    public let availability: ProviderAvailability
    public let localCapability: LocalAnisetteCapability
    /// The exact endpoint and global revision for which M04 verified the row/ProviderID mapping.
    public let endpointDigest: SHA256Digest?
    public let registryID: ConfigSnapshotID?
    /// Replacing this runtime requires a drain even when its current borrower count is zero.
    public let requiresDrain: Bool

    public init(
        scope: ProviderScope, revision: ProviderStateRevision, generations: ContextGenerations,
        selection: AnisetteSelection, availability: ProviderAvailability,
        localCapability: LocalAnisetteCapability, endpointDigest: SHA256Digest? = nil,
        registryID: ConfigSnapshotID? = nil, requiresDrain: Bool
    ) {
        self.scope = scope
        self.revision = revision
        self.generations = generations
        self.selection = selection
        self.availability = availability
        self.localCapability = localCapability
        self.endpointDigest = endpointDigest
        self.registryID = registryID
        self.requiresDrain = requiresDrain
    }

    public var isEligible: Bool {
        availability == .available && (selection.mode == .remote || localCapability.isEligible)
    }

    public var description: String { "ProviderRuntimeStatus(<redacted>)" }
    public var debugDescription: String { description }
}

/// APP-0017 settings act on the account/provider preference scope. Login attempts keep the
/// existing isolated acquisition scope and do not acquire a durable preference scope here.
public struct ProviderTransitionIntent: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let scope: ProviderScope
    public let selection: AnisetteSelection
    public let settingsID: ConfigSnapshotID
    public let registryID: ConfigSnapshotID
    public let generations: ContextGenerations
    public let deadline: MonotonicDeadline

    public init(
        operation: OperationIdentity, scope: ProviderScope, selection: AnisetteSelection,
        settingsID: ConfigSnapshotID, registryID: ConfigSnapshotID,
        generations: ContextGenerations, deadline: MonotonicDeadline
    ) throws {
        guard case .account = scope.owner,
              settingsID.scope == (try scope.protectedStorageScope()),
              registryID.scope == (try Scope(installationID: scope.installationID)),
              settingsID.schemaVersion == SettingSchema.v1Version,
              registryID.schemaVersion == SettingSchema.v1Version,
              generations.account != nil, generations.team == nil,
              generations.device == nil, generations.pairing == nil else {
            throw AnisetteContractFailure.invalidInput(operation: operation, scope: scope)
        }
        self.operation = operation
        self.scope = scope
        self.selection = selection
        self.settingsID = settingsID
        self.registryID = registryID
        self.generations = generations
        self.deadline = deadline
    }

    public var description: String { "ProviderTransitionIntent(<redacted>)" }
    public var debugDescription: String { description }
}

/// ADR-015/029 identify the operator by its endpoint. The prompt presents the operator's
/// origin and the accepted ADI disclosure categories. The full path and query remain private.
public struct RemoteProviderDisclosure: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum DataCategory: String, CaseIterable, Hashable, Sendable {
        case providerIdentifier, adiState, provisioningMessages
    }

    public let intent: ProviderTransitionIntent
    public let ownerRevision: ProviderStateRevision
    public let endpointDigest: SHA256Digest
    public let operatorOrigin: String
    public var dataCategories: [DataCategory] { DataCategory.allCases }

    public init(intent: ProviderTransitionIntent, row: ProviderRegistryEntry, status: ProviderRuntimeStatus) throws {
        guard case .remote(let rowID, _) = intent.selection,
              rowID == row.id, !row.isHidden,
              status.selection == intent.selection, status.scope == intent.scope,
              status.generations == intent.generations, status.registryID == intent.registryID,
              status.endpointDigest == row.endpoint.digest,
              let schemeEnd = row.endpoint.canonicalASCII.range(of: "://"),
              let pathStart = row.endpoint.canonicalASCII[schemeEnd.upperBound...].firstIndex(of: "/") else {
            throw AnisetteContractFailure.stale(operation: intent.operation, scope: intent.scope)
        }
        self.intent = intent
        ownerRevision = status.revision
        endpointDigest = row.endpoint.digest
        operatorOrigin = String(row.endpoint.canonicalASCII[..<pathStart])
    }

    public var description: String { "RemoteProviderDisclosure(<redacted>)" }
    public var debugDescription: String { description }
}

/// Transient content for the existing DecisionPort. The journal's generic DecisionRequest
/// and DecisionAnswer retain their previous representation and carry no disclosure payload.
public struct ProviderConsentPrompt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let request: DecisionRequest
    public let disclosure: RemoteProviderDisclosure

    public init(request: DecisionRequest, disclosure: RemoteProviderDisclosure) throws {
        let intent = disclosure.intent
        guard request.operationID == intent.operation.operationID,
              request.attemptID == intent.operation.attemptID,
              request.generations == intent.generations,
              request.deadline == intent.deadline, request.choices == [.approve, .reject] else {
            throw AnisetteContractFailure.invalidInput(operation: intent.operation, scope: intent.scope)
        }
        self.request = request
        self.disclosure = disclosure
    }

    public var description: String { "ProviderConsentPrompt(<redacted>)" }
    public var debugDescription: String { description }
}

public struct ProviderTransitionPreview: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let intent: ProviderTransitionIntent
    public let status: ProviderRuntimeStatus
    public let disclosure: RemoteProviderDisclosure?

    public init(id: UUID, intent: ProviderTransitionIntent, status: ProviderRuntimeStatus, disclosure: RemoteProviderDisclosure?) {
        self.id = id
        self.intent = intent
        self.status = status
        self.disclosure = disclosure
    }

    public var description: String { "ProviderTransitionPreview(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ProviderTransitionState: Hashable, Sendable {
    case prepared(ProviderTransitionPreview)
    case awaitingConsent, draining, drained, committing
    case committed(ProviderRevision)
    case cancelled(Failure), unavailable(Failure), failed(Failure), drainFailed(Failure), recoveryRequired(Failure)
    case cleanupRecoveryRequired(ProviderCleanupRecoveryFailure)
}

/// Keeps both sides of a failed compensation visible to typed consumers without retaining raw
/// backend errors or private messages. The cleanup owner must retain the exact resource until a
/// later explicit reconciliation succeeds.
public struct ProviderCleanupRecoveryFailure: Error, Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let primaryFailure: Failure
    public let cleanupFailure: Failure
    public let recoveryResourceID: UUID?

    public init(primaryFailure: Failure, cleanupFailure: Failure, recoveryResourceID: UUID? = nil) {
        self.primaryFailure = primaryFailure
        self.cleanupFailure = cleanupFailure
        self.recoveryResourceID = recoveryResourceID
    }

    public var description: String { "ProviderCleanupRecoveryFailure(<redacted>)" }
    public var debugDescription: String { description }
}

/// A runtime acquisition did not return a lease, but could not prove that no resource was
/// created. The exact request remains bound for an explicit runtime reconciliation.
public struct ProviderAcquisitionRecoveryFailure: Error, Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let primaryFailure: Failure
    public let operationID: OperationID
    public let attemptID: AttemptID

    public init(primaryFailure: Failure, operation: OperationIdentity) {
        self.primaryFailure = primaryFailure
        operationID = operation.operationID
        attemptID = operation.attemptID
    }

    public var description: String { "ProviderAcquisitionRecoveryFailure(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ProviderListRefreshState: Hashable, Sendable {
    case idle, offline, refreshing, refreshed, unavailable
    case failed(Failure)
}

/// A successful retrieval is a candidate for explicit review. M02's saved registry and M04
/// live eligibility remain independent. An empty candidate is an actual successful result.
public struct ProviderListCandidate: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let registryID: ConfigSnapshotID
    public let rows: ProviderRegistrySnapshot

    public init(registryID: ConfigSnapshotID, rows: ProviderRegistrySnapshot) {
        self.registryID = registryID
        self.rows = rows
    }

    public var description: String { "ProviderListCandidate(<redacted>)" }
    public var debugDescription: String { description }
}

public struct ProviderRegistryObservation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let savedID: ConfigSnapshotID
    public let savedRows: ProviderRegistrySnapshot
    public let refresh: ProviderListRefreshState
    public let lastGood: ProviderListCandidate?

    public init(
        savedID: ConfigSnapshotID, savedRows: ProviderRegistrySnapshot,
        refresh: ProviderListRefreshState, lastGood: ProviderListCandidate?
    ) {
        self.savedID = savedID
        self.savedRows = savedRows
        self.refresh = refresh
        self.lastGood = lastGood
    }

    public var description: String { "ProviderRegistryObservation(<redacted>)" }
    public var debugDescription: String { description }
}

/// The presentation subset of CON-M04. It uses M02 for saved settings and M04 for all
/// runtime observations and activation. No method accepts UI-provided decisions or gate evidence.
public protocol AnisettePreparationPort: Sendable {
    func observeRegistry() async throws -> AsyncStream<ProviderRegistryObservation>
    func refreshRegistry(expected: ConfigSnapshotID, deadline: MonotonicDeadline) async throws -> ProviderRegistryObservation
    func providerStatus(for scope: ProviderScope, selection: AnisetteSelection) async throws -> ProviderRuntimeStatus?
    func previewTransition(_ intent: ProviderTransitionIntent) async throws -> ProviderTransitionPreview
    func submitTransition(_ preview: ProviderTransitionPreview, interaction: InteractionPolicy) async throws -> ProviderTransitionState
    func transitionState(id: UUID) async -> ProviderTransitionState?
    func release(_ lease: AnisetteLease) async throws
    func reconcileLeaseRelease(_ leaseID: UUID) async throws
    func reconcileAcquisition(_ request: AnisetteRequest) async throws
}

/// Future ANI-0009 transport supplies bounded bytes only. No fallback or automatic installation.
public protocol ProviderListReader: Sendable {
    func readList(at endpoint: ProviderRegistryEndpoint, deadline: MonotonicDeadline) async throws -> Data
}

/// Delivered only by the M04 workflow to its registered runtime. A DecisionID is an audit
/// reference to the answer validated in that workflow and has no independent authority.
public struct ProviderActivation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let preview: ProviderTransitionPreview
    public let decisionID: DecisionID?

    public init(preview: ProviderTransitionPreview, decisionID: DecisionID?) {
        self.preview = preview
        self.decisionID = decisionID
    }

    public var description: String { "ProviderActivation(<redacted>)" }
    public var debugDescription: String { description }
}

public struct ProviderActivationReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let transitionID: UUID
    public let previousScope: ProviderScope
    public let activatedScope: ProviderScope
    public let settingsID: ConfigSnapshotID
    public let registryID: ConfigSnapshotID

    public init(
        transitionID: UUID, previousScope: ProviderScope, activatedScope: ProviderScope,
        settingsID: ConfigSnapshotID, registryID: ConfigSnapshotID
    ) {
        self.transitionID = transitionID
        self.previousScope = previousScope
        self.activatedScope = activatedScope
        self.settingsID = settingsID
        self.registryID = registryID
    }

    public var description: String { "ProviderActivationReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

/// Infrastructure for the selected M04 runtime, injected solely into its owning workflow.
/// A drain fences new borrowers of the exact old generation and waits for existing borrowers;
/// it must never free borrowed resources. It is bound to the activation's id and expected state.
/// Commit must atomically recheck the activation's scope, expected owner and M02 revisions,
/// deadline, eligibility and completed drain before changing state. On interruption it must
/// distinguish a known committed readback from failure, partial or unknown effects. Acquiring
/// also checks the exact active scope and current gates at the actual execution boundary. An
/// acquire failure after entering that boundary is effect-unknown unless the runtime proves
/// .unavailable; in that case the runtime retains the exact request/resource until explicit
/// `reconcileAcquisition` confirms no resource remains. A successful lease is released only
/// through the exact lease identity and release is idempotent for that identity.
public protocol AnisettePreparationRuntime: Sendable {
    /// Nil selection requests the actual active selection; nil result means unknown authority.
    func readStatus(for scope: ProviderScope, selection: AnisetteSelection?) async throws -> ProviderRuntimeStatus?
    func drain(_ activation: ProviderActivation) async throws
    /// Close an exact drain whose activation is known not to have committed. May run in a
    /// cancelled task. This closes only the admission/quiescence fence: it must not claim to
    /// reverse drain effects or restore released resources. Failure leaves protection in place
    /// for owner reconciliation.
    func abandonDrain(_ activation: ProviderActivation) async throws
    func activate(_ activation: ProviderActivation) async throws -> ProviderActivationReceipt
    func acquire(_ request: AnisetteRequest, matching status: ProviderRuntimeStatus) async throws -> AnisetteLease
    /// Releases the exact resource identified by the returned lease. Success confirms release.
    /// A typed unavailable failure guarantees no release effect; partial/unknown and untyped
    /// errors require reconciliation. Implementations must accept cleanup after caller
    /// cancellation and must retain resource ownership on every non-success outcome.
    func release(_ lease: AnisetteLease) async throws
    /// Resolves an acquire call that threw after entering the effect boundary without returning a
    /// lease. Success proves that no resource for this exact request remains active. This call is
    /// explicit and idempotent; it is never issued automatically after an unknown outcome.
    func reconcileAcquisition(_ request: AnisetteRequest) async throws
}

public extension AnisettePreparationRuntime {
    func release(_ lease: AnisetteLease) async throws {
        throw AnisetteContractFailure.unavailable(operation: lease.operation, scope: lease.scope)
    }

    func reconcileAcquisition(_ request: AnisetteRequest) async throws {
        throw AnisetteContractFailure.unavailable(operation: request.operation, scope: request.scope)
    }
}
