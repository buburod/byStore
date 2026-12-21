import Foundation

/// Selects one exact M06 identity and Portal certificate for the existing revocation intent.
/// Both the selection and the frozen effect are inputs to owner admission.
public struct IdentityCertificateRevocationRequest: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let identity: IdentityReference
    public let certificateID: CertificateID
    public let resource: PortalResourceKey
    public let owner: AccountTeamScope
    public let configurationScope: SettingScope
    public let configurationRevision: ConfigurationRevision
    public let intent: EffectIntent

    public var operation: OperationIdentity {
        OperationIdentity(operationID: intent.operationID, attemptID: intent.attemptID)
    }

    public init(identity: IdentityReference, certificateID: CertificateID, resource: PortalResourceKey,
                owner: AccountTeamScope, configurationScope: SettingScope,
                configurationRevision: ConfigurationRevision, intent: EffectIntent) throws {
        guard let teamID = owner.teamID,
              resource.kind == .certificate,
              resource.accountTeam == AccountTeamKey(accountID: owner.accountID, appleTeamID: teamID),
              owner.scope == identity.scope, identity.scope == intent.scope,
              owner.generations == intent.generations,
              identity.generations.account == owner.generations.account,
              identity.generations.team == owner.generations.team,
              configurationScope.identity.installationID == owner.scope.installationID,
              configurationScope.kind == .global || configurationScope.identity == owner.scope,
              intent.kind == .portalMutation, intent.requiresObservation,
              intent.priorDigest != nil, intent.desiredDigest != nil,
              intent.subjectIDs.count == 2,
              Set(intent.subjectIDs) == [.team(resource.accountTeam), .certificate(certificateID)] else {
            throw IdentityContractFailure.invalid(scope: identity.scope)
        }
        self.identity = identity
        self.certificateID = certificateID
        self.resource = resource
        self.owner = owner
        self.configurationScope = configurationScope
        self.configurationRevision = configurationRevision
        self.intent = intent
    }

    public var description: String { "IdentityCertificateRevocationRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// Current authority requested for local owner reconciliation. The original intent has its
/// own frozen identity and deadline. This read/settlement context grants no Portal effect.
public struct IdentityCertificateRevocationResolution: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let owner: AccountTeamScope
    public let configurationRevision: ConfigurationRevision
    public let deadline: MonotonicDeadline

    public init(owner: AccountTeamScope, configurationRevision: ConfigurationRevision,
                deadline: MonotonicDeadline) {
        self.owner = owner
        self.configurationRevision = configurationRevision
        self.deadline = deadline
    }

    public var description: String { "IdentityCertificateRevocationResolution(<redacted>)" }
    public var debugDescription: String { description }
}

/// The owner forwards this exact, transient subject through DecisionPort. The remote
/// observation digest binds the distinct Portal operation, target and revisions.
public struct IdentityCertificateRevocationPrompt: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let request: DecisionRequest
    public let selection: IdentityCertificateRevocationRequest
    public let observationDigest: PortalCertificateObservationDigest

    public init(request: DecisionRequest, selection: IdentityCertificateRevocationRequest,
                observation: PortalCertificateObservation) throws {
        let binding = observation.binding
        guard binding.identity == selection.identity, binding.intent.operation == selection.operation,
              binding.intent.effectID == selection.intent.effectID,
              binding.intent.signingKey.certificateID == selection.certificateID,
              binding.intent.scope == selection.owner, observation.resource == selection.resource,
              binding.configurationRevision == selection.configurationRevision,
              request.operationID == selection.operation.operationID,
              request.attemptID == selection.operation.attemptID,
              request.generations == selection.owner.generations,
              request.deadline == selection.intent.deadline,
              request.choices == [.approve, .reject] else {
            throw IdentityContractFailure.invalid(operation: selection.operation, scope: selection.identity.scope)
        }
        self.request = request
        self.selection = selection
        observationDigest = observation.digest
    }

    public var description: String { "IdentityCertificateRevocationPrompt(<redacted>)" }
    public var debugDescription: String { description }
}

/// A readback of one effect and its local settlement. Its opaque IDs are evidence references.
public struct IdentityCertificateRevocationResult: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public enum State: String, Hashable, Sendable {
        case notDispatched
        case reserved
        case possiblyDispatched
        case confirmedSuccessPendingOwner
        case confirmedRejection
        case partial
        case unknown
        case revoked
    }

    public let operation: OperationIdentity
    public let identity: IdentityReference
    public let state: State
    public let portalOperation: OperationIdentity?
    public let portalEffect: EffectID?
    public let claimID: UUID?

    public init(operation: OperationIdentity, identity: IdentityReference, state: State,
                portalOperation: OperationIdentity?, portalEffect: EffectID?, claimID: UUID?) {
        self.operation = operation
        self.identity = identity
        self.state = state
        self.portalOperation = portalOperation
        self.portalEffect = portalEffect
        self.claimID = claimID
    }

    public var description: String { "IdentityCertificateRevocationResult(\(state.rawValue))" }
    public var debugDescription: String { description }
}

public protocol IdentityCertificateRevocationPort: Sendable {
    func revokeCertificate(_ request: IdentityCertificateRevocationRequest,
                           interaction: InteractionPolicy) async throws -> IdentityCertificateRevocationResult
    func reconcileCertificateRevocation(_ request: IdentityCertificateRevocationRequest,
                                        resolution: IdentityCertificateRevocationResolution) async throws
    -> IdentityCertificateRevocationResult
}

public extension IdentityCertificateRevocationPort {
    func revokeCertificate(_ request: IdentityCertificateRevocationRequest,
                           interaction: InteractionPolicy) async throws -> IdentityCertificateRevocationResult {
        throw IdentityContractFailure.make(.unavailable, operation: request.operation, scope: request.identity.scope)
    }

    func reconcileCertificateRevocation(_ request: IdentityCertificateRevocationRequest,
                                        resolution: IdentityCertificateRevocationResolution) async throws
    -> IdentityCertificateRevocationResult {
        throw IdentityContractFailure.make(.unavailable, operation: request.operation, scope: request.identity.scope)
    }
}

public extension IdentityLifecycleStatus {
    /// Local initiation predicate. M06 independently verifies consent, current owner
    /// bindings and remote eligibility before the existing M17 reservation.
    var admitsNewCertificateRevocation: Bool {
        self == .active || self == .retainedLocalOnly
    }
}
