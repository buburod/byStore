import CryptoKit
import Foundation

/// A protected lifecycle payload for one new key. CSR bytes are public-key material,
/// but the subject and operation linkage stay in the private owner record. Keep the immutable
/// payload behind a reference so it does not enlarge every OwnerStoreRecord on the writer stack.
@_spi(PrivateStore)
public final class CertificateAcquisitionBinding: Hashable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let csr: Data
    public let csrDigest: SHA256Digest
    public let fingerprint: PublicKeyFingerprint
    public let machineName: String
    public let usage: String
    public let keyOwner: KeyOwnerScope
    public let portalGenerations: ContextGenerations
    public let configurationScope: SettingScope
    public let configurationRevision: ConfigurationRevision
    public let certificateReference: SecretRef
    public let dispatch: CertificateAcquisitionDispatch?

    public init(request: CertificateSigningRequest, keyOwner: KeyOwnerScope, portalGenerations: ContextGenerations,
                configurationScope: SettingScope, configurationRevision: ConfigurationRevision, certificateReference: SecretRef,
                dispatch: CertificateAcquisitionDispatch? = nil) throws {
        guard let fingerprint = request.expectedPublicKey, let machine = request.machineName else {
            throw IdentityContractFailure.invalid()
        }
        self.csr = request.bytes
        self.csrDigest = request.digest
        self.fingerprint = fingerprint
        self.machineName = machine.rawValue
        self.usage = request.usage.rawValue
        self.keyOwner = keyOwner
        self.portalGenerations = portalGenerations
        self.configurationScope = configurationScope
        self.configurationRevision = configurationRevision
        self.certificateReference = certificateReference
        self.dispatch = dispatch
        _ = try self.request()
    }

    public func request() throws -> CertificateSigningRequest {
        guard let usage = PortalCertificateUsage(rawValue: usage), csr.count <= CertificateSigningRequest.maximumByteCount,
              Data(SHA256.hash(data: csr)) == csrDigest.bytes else {
            throw IdentityContractFailure.invalid()
        }
        return try CertificateSigningRequest(bytes: csr, digest: csrDigest, machineName: .init(rawValue: machineName),
                                             usage: usage, expectedPublicKey: fingerprint)
    }

    public func validate(scope: Scope, generations: ContextGenerations, operation: OperationIdentity) throws {
        let session = portalGenerations.session
        guard let account = scope.accountID, let team = scope.teamID, session != nil,
              scope.deviceID == nil, scope.appID == nil, scope.sourceID == nil,
              [.global, .account, .team].contains(configurationScope.kind),
              configurationScope.identity.installationID == scope.installationID,
              configurationScope.identity.accountID.map({ $0 == account }) ?? true,
              configurationScope.identity.teamID.map({ $0 == team }) ?? true,
              generations == ContextGenerations(account: portalGenerations.account, team: portalGenerations.team) else {
            throw IdentityContractFailure.stale(operation: operation, scope: scope)
        }
        switch keyOwner {
        case .team(let owner) where owner == AccountTeamKey(accountID: account, appleTeamID: team): break
        case .account(let owner) where owner == account: break
        default: throw IdentityContractFailure.stale(operation: operation, scope: scope)
        }
        _ = try AccountTeamScope(scope: scope, generations: portalGenerations)
        _ = try request()
        try certificateReference.validate(owner: .identities, purpose: .identityCertificateMaterial, scope: scope,
                                          generations: generations, protectionClass: .identityCertificateMaterial)
        if let dispatch { try dispatch.validate(operation: operation, scope: scope) }
    }

    public func binding(_ proposed: CertificateAcquisitionDispatch) throws -> CertificateAcquisitionBinding {
        guard dispatch == nil || dispatch == proposed else { throw IdentityContractFailure.invalid() }
        return try CertificateAcquisitionBinding(request: request(), keyOwner: keyOwner, portalGenerations: portalGenerations,
                        configurationScope: configurationScope, configurationRevision: configurationRevision, certificateReference: certificateReference,
                        dispatch: proposed)
    }

    /// A transition can attach one exact dispatch. Every other field is immutable.
    public func preserves(_ prior: CertificateAcquisitionBinding) -> Bool {
        guard prior.dispatch == nil else { return self == prior }
        guard let dispatch else { return self == prior }
        return (try? prior.binding(dispatch)) == self
    }

    public static func == (lhs: CertificateAcquisitionBinding, rhs: CertificateAcquisitionBinding) -> Bool {
        lhs.csr == rhs.csr && lhs.csrDigest == rhs.csrDigest && lhs.fingerprint == rhs.fingerprint
            && lhs.machineName == rhs.machineName && lhs.usage == rhs.usage && lhs.keyOwner == rhs.keyOwner
            && lhs.portalGenerations == rhs.portalGenerations && lhs.configurationScope == rhs.configurationScope
            && lhs.configurationRevision == rhs.configurationRevision && lhs.certificateReference == rhs.certificateReference
            && lhs.dispatch == rhs.dispatch
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(csrDigest)
        hasher.combine(fingerprint)
        hasher.combine(machineName)
        hasher.combine(usage)
        hasher.combine(keyOwner)
        hasher.combine(portalGenerations)
        hasher.combine(configurationScope)
        hasher.combine(configurationRevision)
        hasher.combine(certificateReference)
        hasher.combine(dispatch)
    }

    public var description: String { "CertificateAcquisitionBinding(<redacted>)" }
    public var debugDescription: String { description }
}

/// The durable intent contains the values needed to reconstruct the same command after restart.
/// A fresh monotonic deadline may bound an observation. It never gives permission to submit.
@_spi(PrivateStore)
public struct CertificateAcquisitionDispatch: Hashable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let effectID: EffectID
    public let priorDigest: SHA256Digest
    public let planRevision: UInt64
    public let planDigest: SHA256Digest

    public init(effectID: EffectID, priorDigest: SHA256Digest, version: OperationPlanVersion) {
        self.effectID = effectID
        self.priorDigest = priorDigest
        self.planRevision = version.revision
        self.planDigest = version.digest
    }

    func validate(operation: OperationIdentity, scope: Scope) throws {
        guard planRevision > 0, effectID.rawValue != zeroIdentityAcquisitionID else {
            throw IdentityContractFailure.invalid(operation: operation, scope: scope)
        }
    }

    public var description: String { "CertificateAcquisitionDispatch(<redacted>)" }
    public var debugDescription: String { description }
}

private let zeroIdentityAcquisitionID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

@_spi(PrivateStore)
public extension IdentityLifecycleRecord {
    func publishedAcquisition() throws -> IdentityReference {
        guard kind == .certificateAcquisition, state == .terminalConfirmed,
              let identityID, let identityRevision, let inventoryRevision else {
            throw IdentityContractFailure.invalid(operation: operation, scope: scope)
        }
        return try IdentityReference(identityID: identityID, scope: scope, generations: generations,
            inventoryRevision: IdentityInventoryRevision(rawValue: inventoryRevision),
            identityRevision: IdentityRevision(rawValue: identityRevision))
    }

    func issuance(subject: AccountTeamScope, deadline: MonotonicDeadline) throws -> (PortalCommand, EffectIntent) {
        guard kind == .certificateAcquisition, let acquisitionBinding, let dispatch = acquisitionBinding.dispatch,
              subject.scope == scope, subject.generations == acquisitionBinding.portalGenerations,
              let teamID = subject.teamID else {
            throw IdentityContractFailure.stale(operation: operation, scope: scope)
        }
        let team = AccountTeamKey(accountID: subject.accountID, appleTeamID: teamID)
        let key = try PortalResourceKey(accountTeam: team, kind: .certificate, resourceID: acquisitionBinding.fingerprint.digest.hex)
        let command = try PortalCommand(scope: subject, operation: operation, effectID: dispatch.effectID,
            mutation: .submitCertificateCSR(key: key, request: acquisitionBinding.request()),
            preconditions: [.init(key: key, expectedRevision: nil)], expectedPriorStateDigest: dispatch.priorDigest,
            desiredStateDigest: acquisitionBinding.csrDigest, observedPolicy: .create)
        let effect = EffectIntent(operationID: operation.operationID, effectID: dispatch.effectID, attemptID: operation.attemptID,
            planVersion: .init(revision: dispatch.planRevision, digest: dispatch.planDigest), kind: .portalMutation,
            scope: scope, generations: subject.generations, subjectIDs: [.team(team), key.evidenceSubject],
            desiredDigest: acquisitionBinding.csrDigest, priorDigest: dispatch.priorDigest, deadline: deadline, requiresObservation: true)
        return (command, effect)
    }
}

/// A separately observed M05 result for the issued resource. Only an authenticated M05
/// read can supply it. The M17 publication checks the matching durable receipt again.
@_spi(PrivateStore)
public struct IssuedCertificateMaterial: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let receipt: PortalReceipt
    public let resource: PortalResourceKey
    public let certificateID: CertificateID
    public let leafDER: Data

    public init(receipt: PortalReceipt, leafDER: Data) throws {
        guard receipt.certainty == .confirmed, receipt.resourceResults.count == 1,
              let result = receipt.resourceResults.first, let issued = result.createdResource,
              issued.kind == .certificate, case .present(_, let leafDigest) = result.state,
              !leafDER.isEmpty, leafDER.count <= IdentityCertificateMaterialBundle.maximumEncodedBytes,
              Data(SHA256.hash(data: leafDER)) == leafDigest.bytes else {
            throw IdentityContractFailure.invalid(operation: receipt.operation, scope: receipt.scope.scope)
        }
        self.receipt = receipt
        self.resource = issued
        self.certificateID = CertificateID(digest: leafDigest)
        self.leafDER = leafDER
    }

    public var description: String { "IssuedCertificateMaterial(<redacted>)" }
    public var debugDescription: String { description }
}

@_spi(PrivateStore)
public protocol CertificateAcquisitionPortal: PortalPort {
    func submitAcquisition(_ command: PortalCommand, effect: EffectIntent,
                           configuration: ConfigurationRevision, session: SessionLease) async throws -> PortalReceipt
    /// Reads the exact journal entry. Absence and uncertainty do not authorize a retry.
    func certificateAcquisitionReceipt(_ command: PortalCommand, effect: EffectIntent,
                                       configuration: ConfigurationRevision, session: SessionLease) async throws -> PortalReceipt?
    func issuedCertificate(_ command: PortalCommand, effect: EffectIntent, receipt: PortalReceipt,
                           configuration: ConfigurationRevision, session: SessionLease) async throws -> IssuedCertificateMaterial
}

@_spi(PrivateStore)
public protocol CertificateAcquisitionCustody: Sendable {
    func stageAcquisition(_ request: IdentityAcquisition, session: SessionLease, machineName: PortalDisplayName,
                          usage: PortalCertificateUsage, configurationScope: SettingScope, configurationRevision: ConfigurationRevision) async throws -> IdentityLifecycleRecord
    func acquisition(_ request: IdentityAcquisition, session: SessionLease) async throws -> IdentityLifecycleRecord?
    func advanceAcquisition(_ record: IdentityLifecycleRecord, state: IdentityLifecycleState,
                            dispatch: CertificateAcquisitionDispatch?, request: IdentityAcquisition,
                            session: SessionLease) async throws -> IdentityLifecycleRecord
    func activateAcquisition(_ record: IdentityLifecycleRecord, material: IssuedCertificateMaterial,
                             request: IdentityAcquisition, session: SessionLease) async throws -> IdentityReference
}

@_spi(PrivateStore)
public extension IdentityLifecycleState {
    var holdsAcquisition: Bool {
        [.admitted, .resourceOwned, .handoffAuthorized, .outcomeUnknown, .outcomePartial].contains(self)
    }

    func permitsAcquisitionTransition(to proposed: Self) -> Bool {
        let stopsWithoutDispatch: Set<Self> = [.refused, .cancelled, .expired]
        switch self {
        case .admitted: return proposed == .resourceOwned || stopsWithoutDispatch.contains(proposed)
        case .resourceOwned: return proposed == .handoffAuthorized || stopsWithoutDispatch.contains(proposed)
        case .handoffAuthorized:
            return [.terminalConfirmed, .outcomeUnknown, .outcomePartial].contains(proposed)
                || stopsWithoutDispatch.contains(proposed)
        case .outcomeUnknown, .outcomePartial:
            return proposed == .terminalConfirmed || (self == .outcomeUnknown && proposed == .outcomePartial)
        default: return false
        }
    }
}
