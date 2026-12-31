import Foundation
import CryptoKit
import Dispatch
@_spi(PrivateStore) import ByStoreDomain

enum IdentitiesRepositoryFailure {
    static func make(
        _ code: FailureCode,
        operation: OperationIdentity? = nil,
        scope: Scope? = nil
    ) -> Failure {
        let isCancellation = code == .cancelled
        return Failure(
            classification: FailureClassification(
                domain: isCancellation ? .cancellation
                    : ((code == .staleGeneration || code == .userRejected) ? .authorization : .persistence),
                code: code,
                phase: code == .unknownOutcome ? .committing : (isCancellation ? .observing : .validating),
                retry: code == .unknownOutcome ? .afterReconciliation
                    : ((code == .staleGeneration || isCancellation) ? .newAttempt : .never),
                effectCertainty: code == .unknownOutcome ? .unknown : (isCancellation ? .cancelled : .unavailable),
                recoveryAction: code == .unknownOutcome ? .reconcileEffect
                    : ((code == .staleGeneration || isCancellation) ? .startNewAttempt : .none)
            ),
            operationID: operation?.operationID,
            attemptID: operation?.attemptID,
            scope: scope
        )
    }

    static func invalid(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(.invalidInput, operation: operation, scope: scope)
    }

    static func stale(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(.staleGeneration, operation: operation, scope: scope)
    }

    static func cancelled(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(.cancelled, operation: operation, scope: scope)
    }

    static func unavailable(scope: Scope? = nil) -> Failure {
        make(.unavailable, scope: scope)
    }
}

/// Distinguishes durable legacy metadata from a record carrying an exact protected-key reference.
/// Neither state is, by itself, current signing authority; M06 must revalidate the vault and policy.
public enum IdentityKeyBindingState: String, Hashable, Sendable {
    case exactReferenceRecorded
    case legacyReferenceUnavailable
}

/// Redacted owner read. The vault reference remains inside the M06 persistence boundary.
public struct IdentityRepositoryValue: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let report: IdentityReport
    public let recordRevision: UInt64
    public let keyBindingState: IdentityKeyBindingState

    init(report: IdentityReport, recordRevision: UInt64, keyBindingState: IdentityKeyBindingState) {
        self.report = report
        self.recordRevision = recordRevision
        self.keyBindingState = keyBindingState
    }

    public var description: String { "IdentityRepositoryValue(<redacted>)" }
    public var debugDescription: String { description }
}

/// Internal command envelope for M06's durable lifecycle snapshot. It is not a public authority
/// token; only infrastructure owner code can call the repository method that accepts it.
struct IdentityLifecycleDraft: Hashable, Sendable {
    let operation: OperationIdentity
    let kind: IdentityLifecycleKind
    let state: IdentityLifecycleState
    let subjectID: UUID
    let identityID: IdentityID?
    let identityRevision: UInt64?
    let inventoryRevision: UInt64?
    let scope: Scope
    let generations: ContextGenerations
    let keyReference: SecretRef?
    let protectedFile: ProtectedFileReference?
    let purpose: String?
    let format: String?
    let destination: String?
    let recipientID: UUID?
    let consentRequestID: UUID?
    let leaseID: UUID?
    let terminalReceiptID: UUID?
    let transitionID: UUID
    var importBinding: IdentityImportStagingBinding? = nil
    var acquisitionBinding: CertificateAcquisitionBinding? = nil
}

struct IdentityLifecycleCommitReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Disposition: Hashable, Sendable { case committed, reconciled }
    let record: IdentityLifecycleRecord
    let recordRevision: UInt64
    let originalCommitRevision: StoreRevision
    let currentStoreRevision: StoreRevision
    let disposition: Disposition

    var description: String { "IdentityLifecycleCommitReceipt(<redacted>)" }
    var debugDescription: String { description }
}

private struct IdentityLifecycleDigestMaterial: Codable, Sendable {
    let formatVersion: Int
    let operation: OperationIdentity
    let kind: String
    let state: String
    let subjectID: UUID
    let identityID: IdentityID?
    let identityRevision: UInt64?
    let inventoryRevision: UInt64?
    let scope: Scope
    let generations: ContextGenerations
    let keyReference: SecretRef?
    let protectedFile: ProtectedFileReference?
    let purpose: String?
    let format: String?
    let destination: String?
    let recipientID: UUID?
    let consentRequestID: UUID?
    let leaseID: UUID?
    let terminalReceiptID: UUID?
    let transitionID: UUID
    let transitionSequence: UInt64
    let batchID: UUID
    let expectedStoreRevision: UInt64
    let expectedRecordRevision: UInt64?
    let importBinding: IdentityImportStagingBinding?
    let acquisitionBinding: CertificateAcquisitionBinding?
}

private struct PendingIdentityExport: Sendable {
    enum State: Sendable {
        case admitted
        case awaitingDecision
        case approved(IdentityProtectedTransferRequest)
        case consumed
    }

    let admission: IdentityProtectedDestinationAdmission
    let recipient: ProtectedIdentityRecipientBinding
    let binding: IdentityKeyBindingRecord
    let revision: StoreRevision
    var state: State
}

/// M06's revision-bound identity repository over the existing M17 private store.
/// It adds no storage authority: writes use the existing scoped owner batch and compare-and-swap.
struct IdentityCertificateRevocationServices: Sendable {
    let portal: SideSignPortalAdapter
    let authority: any PortalCertificateAuthorityFence
    let clock: any MonotonicClock
}

/// Minted only after M06 validates the answer against the exact foreground prompt.
struct IdentityCertificateRevocationConsent: Sendable {
    private let decision: DecisionID
    private let observation: PortalCertificateObservation
    private let signingSession: SessionLease
    private let portalSession: SessionLease
    private let identityEffect: EffectIntent
    private let portalEffect: EffectIntent
    private let leaf: SecretRef
    private let configurationScope: SettingScope

    fileprivate init(decision: DecisionID, observation: PortalCertificateObservation, signingSession: SessionLease,
                     portalSession: SessionLease, identityEffect: EffectIntent, portalEffect: EffectIntent,
                     leaf: SecretRef, configurationScope: SettingScope) {
        self.decision = decision
        self.observation = observation
        self.signingSession = signingSession
        self.portalSession = portalSession
        self.identityEffect = identityEffect
        self.portalEffect = portalEffect
        self.leaf = leaf
        self.configurationScope = configurationScope
    }

    func matches(_ authorization: PortalCertificateAuthorization) -> Bool {
        decision.rawValue == authorization.consentID && observation == authorization.original
            && signingSession == authorization.signingSession && portalSession == authorization.portalSession
            && identityEffect == authorization.identityEffect && portalEffect == authorization.portalEffect
            && leaf == authorization.ownerLeafReference && configurationScope == authorization.configurationScope
    }
}

public actor IdentitiesRepository: ResourceOwnerRecoveryPort, IdentityProtectedExportPort, IdentityCertificateRevocationPort {
    struct HandoffAuthority: Sendable {
        let accounts: AccountsRepository
        let scope: AccountTeamScope
    }

    private static let certificateMaterialLeaseCleanupNanoseconds: UInt64 = 5_000_000_000
    private let store: PrivateStore
    private let schema: StoreSchema
    private let certificateVault: ScopedVault?
    private let decisionPort: (any DecisionPort)?
    private let exportFiles: ProtectedFileStore?
    private let exportInput: (any VaultSecretInputAccess)?
    typealias AccountLease = @Sendable (AccountTeamScope, ApplePurpose) async throws -> SessionLease
    private let accountLease: AccountLease?
    private let handoffAuthority: HandoffAuthority?
    private let certificateRevocation: IdentityCertificateRevocationServices?
    private var activeCertificateRevocations: Set<OperationID> = []
    // Holds exact verified replies that could not yet be written to the M17 journal. Each
    // pending value belongs to a durable claim and grants only an outcome-save retry.
    private var pendingCertificateReplies: [OperationID: PortalCertificateOutcomePending] = [:]
    private var pendingExports: [UUID: PendingIdentityExport] = [:]
#if DEBUG
    enum ExportTestPoint: Sendable, Equatable { case serialized, leaseBound, handoffAuthorized }
    private var exportTestBarrier: (@Sendable (ExportTestPoint) async -> Void)?
    private var acquisitionTestAnchors: [Data] = []
    func setAcquisitionTestAnchors(_ anchors: [Data]) {
        acquisitionTestAnchors = anchors
    }
    func setExportTestBarrier(_ barrier: @escaping @Sendable (ExportTestPoint) async -> Void) {
        exportTestBarrier = barrier
    }
#endif

    public nonisolated var owner: ProtectedValueOwner { .identities }

    public init(store: PrivateStore, schema: StoreSchema, certificateVault: ScopedVault? = nil,
                decisionPort: (any DecisionPort)? = nil, exportFiles: ProtectedFileStore? = nil,
                exportInput: (any VaultSecretInputAccess)? = nil, accounts: (any AccountsPort)? = nil) {
        self.init(store: store, schema: schema, certificateVault: certificateVault, decisionPort: decisionPort,
                  exportFiles: exportFiles, exportInput: exportInput, accounts: accounts, certificateRevocation: nil)
    }

    init(store: PrivateStore, schema: StoreSchema, certificateVault: ScopedVault?,
         decisionPort: (any DecisionPort)?, exportFiles: ProtectedFileStore? = nil,
         exportInput: (any VaultSecretInputAccess)? = nil, accounts: (any AccountsPort)?,
         certificateRevocation: IdentityCertificateRevocationServices?, accountLease: AccountLease? = nil,
         handoffAuthority: HandoffAuthority? = nil) {
        self.certificateRevocation = certificateRevocation
        self.handoffAuthority = handoffAuthority
        if let accounts {
            self.accountLease = { try await accounts.lease($0, purpose: $1) }
        } else {
            self.accountLease = accountLease
        }
        self.store = store
        self.schema = schema
        self.certificateVault = certificateVault
        self.decisionPort = decisionPort
        self.exportFiles = exportFiles
        self.exportInput = exportInput
    }

    /// M06 records the exact prospective resources before submitting either M17 write. A
    /// failure or process exit leaves this record protective, never a published identity.
    func stagePKCS12Candidate(
        id: UUID, signingKey: SigningIdentityKey, privateKey: Data, certificateBundle: Data,
        certificateInputID: UUID, evidence: IdentityImportEvidence, validity: CertificateValidity,
        input: ProtectedIdentityInput
    ) async throws -> IdentityCandidate {
        guard let vault = certificateVault else {
            throw IdentitiesRepositoryFailure.unavailable(scope: input.scope)
        }
        let scope = input.scope, generations = input.generations, operation = input.operation
        func check() throws {
            try input.validate(at: MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds))
        }
        try check()
        let key = try await vault.prepareDecodedIdentityReference(
            inputID: id, purpose: .signingKey, namespace: .signingKeyFingerprint(signingKey.publicKeyFingerprint),
            operation: operation, scope: scope, generations: generations, deadline: input.deadline)
        let certificate = try await vault.prepareDecodedIdentityReference(
            inputID: certificateInputID, purpose: .identityCertificateMaterial, namespace: nil,
            operation: operation, scope: scope, generations: generations, deadline: input.deadline)
        let binding = IdentityImportStagingBinding(
            candidateID: id, candidateRevision: 1, signingKey: signingKey, certificateReference: certificate,
            inputDigest: evidence.inputDigest, risks: evidence.risks.sorted { $0.rawValue < $1.rawValue },
            validity: validity, deadline: input.deadline)
        let candidate = try IdentityCandidate(
            id: id, revision: IdentityCandidateRevision(rawValue: 1), operation: operation, scope: scope,
            generations: generations, signingKey: signingKey, stagedKey: key,
            stagedCertificateMaterial: certificate, importEvidence: evidence, validity: validity,
            origin: .imported, deadline: input.deadline)
        let transition = UUID()
        var draft = IdentityLifecycleDraft(
            operation: operation, kind: .pkcs12Import, state: .admitted, subjectID: key.id,
            identityID: nil, identityRevision: nil, inventoryRevision: nil, scope: scope,
            generations: generations, keyReference: key, protectedFile: nil, purpose: nil, format: nil,
            destination: nil, recipientID: nil, consentRequestID: nil, leaseID: nil,
            terminalReceiptID: nil, transitionID: transition, importBinding: binding)
        let revision = try await store.revision(for: scope, generations: generations)
        try check()
        let admitted = try await persistLifecycleTransition(
            draft, batchID: transition, expectedStoreRevision: revision, expectedRecordRevision: nil,
            deadline: input.deadline)

        // Never retry a submitted write on an unknown result. The admitted record already
        // protects both exact references, including when cancellation interrupts this task.
        try check()
        let keyReceipt = try await vault.storeDecodedIdentityMaterial(
            privateKey, inputID: id, purpose: .signingKey, namespace: .signingKeyFingerprint(signingKey.publicKeyFingerprint),
            operation: operation, scope: scope, generations: generations, deadline: input.deadline)
        guard case .stored(let actualKey) = keyReceipt.outcome, actualKey == key else {
            throw Self.stagingFailure(keyReceipt, operation: operation, scope: scope)
        }
        try check()
        let certificateReceipt = try await vault.storeDecodedIdentityMaterial(
            certificateBundle, inputID: certificateInputID, purpose: .identityCertificateMaterial, namespace: nil,
            operation: operation, scope: scope, generations: generations, deadline: input.deadline)
        guard case .stored(let actualCertificate) = certificateReceipt.outcome, actualCertificate == certificate else {
            throw Self.stagingFailure(certificateReceipt, operation: operation, scope: scope)
        }
        try check()
        let ownedTransition = UUID()
        draft = IdentityLifecycleDraft(
            operation: operation, kind: .pkcs12Import, state: .resourceOwned, subjectID: key.id,
            identityID: nil, identityRevision: nil, inventoryRevision: nil, scope: scope,
            generations: generations, keyReference: key, protectedFile: nil, purpose: nil, format: nil,
            destination: nil, recipientID: nil, consentRequestID: nil, leaseID: nil,
            terminalReceiptID: nil, transitionID: ownedTransition, importBinding: binding)
        _ = try await persistLifecycleTransition(
            draft, batchID: ownedTransition, expectedStoreRevision: admitted.currentStoreRevision,
            expectedRecordRevision: admitted.recordRevision, deadline: input.deadline)
        try check()
        try candidate.validate(at: MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds))
        return candidate
    }

    private static func stagingFailure(_ receipt: VaultReceipt, operation: OperationIdentity, scope: Scope) -> Failure {
        switch receipt.outcome {
        case .partial(let failure), .unknown(let failure): failure
        default: IdentitiesRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
    }

    /// M06 obtains the decision itself. A caller-supplied acknowledgement cannot publish a
    /// staged import. The existing lifecycle record consumes the decision before publication;
    /// the identity and terminal lifecycle record are then committed in one M17 transaction.
    public func commitPKCS12Candidate(
        _ candidate: IdentityCandidate, interaction: InteractionPolicy
    ) async throws -> IdentityID {
        let scope = candidate.scope, generations = candidate.generations, operation = candidate.operation
        func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) }
        try candidate.validate(at: now())
        guard interaction == .foreground, let decisionPort, let evidence = candidate.importEvidence,
              candidate.origin == .imported, let team = candidate.signingKey.accountTeam,
              let certificate = candidate.stagedCertificateMaterial else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }
        func matchingRecord() async throws -> (IdentityLifecycleRecord, UInt64) {
            guard let current = try await readLifecycleRaw(operation: operation, scope: scope, generations: generations),
                  current.record.kind == .pkcs12Import, current.record.state == .resourceOwned,
                  current.record.keyReference == candidate.stagedKey,
                  let binding = current.record.importBinding,
                  binding.candidateID == candidate.id, binding.candidateRevision == candidate.revision.rawValue,
                  binding.signingKey == candidate.signingKey, binding.certificateReference == certificate,
                  binding.inputDigest == evidence.inputDigest, Set(binding.risks) == evidence.risks,
                  binding.validityNotBefore == candidate.validity.notBefore,
                  binding.validityNotAfter == candidate.validity.notAfter,
                  binding.candidateDeadlineUptime == candidate.deadline.instant.uptimeNanoseconds else {
                throw IdentitiesRepositoryFailure.stale(operation: operation, scope: scope)
            }
            try candidate.validate(at: now())
            return (current.record, current.recordRevision)
        }
        _ = try await matchingRecord()
        let request = try DecisionRequest(id: DecisionID(UUID()), operationID: operation.operationID,
            attemptID: operation.attemptID, generations: generations, deadline: candidate.deadline,
            choices: [.approve, .reject])
        let answer: DecisionAnswer
        if evidence.risks.isEmpty {
            answer = try await decisionPort.request(request, interaction: interaction)
        } else {
            answer = try await decisionPort.request(IdentityImportRiskPrompt(request: request, candidate: candidate),
                                                    interaction: interaction)
        }
        try candidate.validate(at: now())
        let choice: DecisionChoice
        do {
            choice = try request.validate(answer, in: DecisionValidationContext(operationID: operation.operationID,
                attemptID: operation.attemptID, generations: generations), at: now())
        } catch {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: scope)
        }
        guard choice == .approve else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }
        let acknowledgement: IdentityImportRiskAcknowledgement? = evidence.risks.isEmpty ? nil : try .init(
            decisionID: request.id, inputDigest: evidence.inputDigest, operation: operation, candidateID: candidate.id,
            candidateRevision: candidate.revision, scope: scope, generations: generations,
            risks: evidence.risks, deadline: candidate.deadline)
        let authorization = ImportAuthorization(authorizationID: UUID(), decisionID: request.id, operation: operation,
            candidateID: candidate.id, candidateRevision: candidate.revision, scope: scope, generations: generations,
            keyOwner: .team(team), explicitApproval: true, expectedIdentityRevision: nil,
            deadline: candidate.deadline, riskAcknowledgement: acknowledgement)
        try authorization.validate(candidate: candidate, at: now())
        let (record, recordRevision) = try await matchingRecord()
        let report = try Self.importedReport(candidate, team: team)
        try await validateProposedCertificateMaterial(certificate, identity: report, operation: operation,
                                                      deadline: candidate.deadline)
        guard let certificateVault else { throw IdentitiesRepositoryFailure.unavailable(scope: scope) }
        try await certificateVault.verifyStagedDecodedIdentityKey(candidate.stagedKey, inputID: candidate.id,
            fingerprint: candidate.signingKey.publicKeyFingerprint, operation: operation, deadline: candidate.deadline)
        let revision = try await store.revision(for: scope, generations: generations)
        try candidate.validate(at: now())
        let consumedDraft = Self.importDraft(record, state: .consentConsumed, consent: request.id.rawValue,
                                             receipt: nil, transition: UUID())
        let consumed = try await persistLifecycleTransition(consumedDraft, batchID: consumedDraft.transitionID,
            expectedStoreRevision: revision, expectedRecordRevision: recordRevision, deadline: candidate.deadline)
        // A cancellation here leaves the consumed decision and exact resources protected. It
        // never publishes, reuses the decision, or retries a mutation automatically.
        try candidate.validate(at: now())
        let batchID = UUID()
        let terminalDraft = Self.importDraft(consumed.record, state: .terminalConfirmed, consent: request.id.rawValue,
                                              receipt: batchID, transition: batchID)
        let next = try consumed.currentStoreRevision.successor()
        guard let sequence = Self.increment(consumed.recordRevision) else {
            throw IdentitiesRepositoryFailure.invalid(operation: operation, scope: scope)
        }
        let terminal = try Self.makeLifecycleRecord(terminalDraft, sequence: sequence,
            expectedStoreRevision: consumed.currentStoreRevision, expectedRecordRevision: consumed.recordRevision,
            batchID: batchID, committedStoreRevision: next.value)
        let binding = try IdentityKeyBindingRecord(identity: report, keyReference: candidate.stagedKey,
                                                   certificateMaterialReference: certificate)
        let plan = try OwnerMutationPlan(id: batchID, owner: .identities, operation: operation, scope: scope,
            generations: generations, deadline: candidate.deadline,
            mutations: [.upsert(.identityKeyBinding(binding)), .upsert(.identityLifecycle(terminal))])
        try authorization.validate(candidate: candidate, at: now())
        do {
            let receipt = try await store.commitIdentityCertificateMaterialMutation(plan,
                expectedRevision: consumed.currentStoreRevision)
            if case .committed = receipt.disposition { return report.identityID }
        } catch let failure as Failure where failure.code == .duplicateIdentity || failure.code == .conflictingIdentity {
            // The store rejected the publication before saving. Keep the staged resources under
            // their durable lifecycle and record refusal when the exact consumed state still
            // exists. A failed receipt update leaves that evidence for recovery.
            let refused = Self.importDraft(consumed.record, state: .refused, consent: request.id.rawValue,
                                           receipt: nil, transition: UUID())
            _ = try? await persistLifecycleTransition(refused, batchID: refused.transitionID,
                expectedStoreRevision: consumed.currentStoreRevision,
                expectedRecordRevision: consumed.recordRevision, deadline: candidate.deadline)
            throw failure
        } catch let failure as Failure where failure.code == .unknownOutcome || failure.code == .cancelled {
            // Read back outside the cancelled task; never resubmit the write.
        }
        let reconciled = await Task.detached { [self] in
            do {
                let current = try await readLifecycleRaw(operation: operation, scope: scope, generations: generations)
                let identity = try await readRaw(identityID: report.identityID, scope: scope, generations: generations)
                return current?.record == terminal && identity?.record == .identityKeyBinding(binding)
            } catch { return false }
        }.value
        guard reconciled else {
            throw IdentitiesRepositoryFailure.make(.unknownOutcome, operation: operation, scope: scope)
        }
        return report.identityID
    }

    private static func importedReport(_ candidate: IdentityCandidate, team: AccountTeamKey) throws -> IdentityReport {
        let certificate = try CertificateMetadata(certificateID: candidate.signingKey.certificateID,
            publicKeyFingerprint: candidate.signingKey.publicKeyFingerprint, subject: nil, issuer: nil,
            teamClaim: nil, remoteCertificateID: nil, validity: candidate.validity, issuerTrust: .unknown,
            revocation: CertificateRevocationEvidence(status: .unknown, evidenceLevel: nil, observedAt: nil))
        return try IdentityReport(identityID: IdentityID(candidate.id), signingKey: candidate.signingKey,
            keyOwner: .team(team), scope: candidate.scope, generations: candidate.generations,
            revision: IdentityRevision(rawValue: 1), lifecycleStatus: .retainedLocalOnly,
            keyAvailability: .available, keyCorrespondence: .verified, certificate: certificate,
            profileMembership: IdentityProfileMembership(status: .unknown, profileIDs: []), observedAt: Date())
    }

    private static func importDraft(_ record: IdentityLifecycleRecord, state: IdentityLifecycleState,
                                    consent: UUID, receipt: UUID?, transition: UUID) -> IdentityLifecycleDraft {
        IdentityLifecycleDraft(operation: record.operation, kind: .pkcs12Import, state: state,
            subjectID: record.subjectID, identityID: nil, identityRevision: nil, inventoryRevision: nil,
            scope: record.scope, generations: record.generations, keyReference: record.keyReference,
            protectedFile: nil, purpose: nil, format: nil, destination: nil, recipientID: nil,
            consentRequestID: consent, leaseID: nil, terminalReceiptID: receipt, transitionID: transition,
            importBinding: record.importBinding)
    }


    /// M06-owned exact certificate-material read. The opaque M17 reference is obtained only
    /// from the matching durable identity row and is revalidated after the vault suspension.
    public func readCertificateMaterial(
        _ request: IdentityCertificateMaterialRequest
    ) async throws -> IdentityCertificateMaterialRead {
        let now = MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
        try request.validate(at: now)
        guard let certificateVault else {
            throw IdentitiesRepositoryFailure.unavailable(scope: request.identity.scope)
        }

        _ = try await inspect(request.identity)
        guard !Task.isCancelled else {
            throw IdentitiesRepositoryFailure.cancelled(operation: request.operation, scope: request.identity.scope)
        }
        guard let current = try await readRaw(
            identityID: request.identity.identityID,
            scope: request.identity.scope,
            generations: request.identity.generations
        ), case .identityKeyBinding(let binding)? = current.record,
              binding.identity.revision == request.identity.identityRevision,
              let materialReference = binding.certificateMaterialReference else {
            throw IdentitiesRepositoryFailure.unavailable(scope: request.identity.scope)
        }
        try materialReference.validate(
            owner: .identities,
            purpose: .identityCertificateMaterial,
            scope: request.identity.scope,
            generations: request.identity.generations,
            protectionClass: .identityCertificateMaterial
        )

        let authorization = try VaultScope(
            owner: .identities,
            operation: request.operation,
            scope: request.identity.scope,
            generations: request.identity.generations,
            allowedActions: [.borrow, .release],
            allowedPurposes: [.identityCertificateMaterial],
            deadline: request.deadline
        )
        let command = VaultCommand.borrow(
            materialReference,
            operation: request.operation,
            leaseDeadline: request.deadline
        )
        let receipt = try await certificateVault.vault(command, authorization: authorization)
        guard case .borrowed(let lease) = receipt.outcome else {
            throw IdentitiesRepositoryFailure.unavailable(scope: request.identity.scope)
        }
        let buffer = IdentityCertificateBytesBuffer()
        do {
            try await certificateVault.withBorrowedSecret(lease, authorization: authorization) { bytes in
                guard bytes.count <= IdentityCertificateMaterialBundle.maximumEncodedBytes,
                      let baseAddress = bytes.baseAddress else {
                    throw IdentitiesRepositoryFailure.invalid(scope: request.identity.scope)
                }
                buffer.set(Data(bytes: baseAddress, count: bytes.count))
            }
        } catch {
            // Preserve the original read error if cleanup also fails. The bounded lease remains
            // time-limited by M17, and no bytes are returned on either failure.
            _ = try? await releaseCertificateMaterialLease(lease)
            throw error
        }
        let releaseReceipt = try await releaseCertificateMaterialLease(lease)
        guard case .released(let releasedReference) = releaseReceipt.outcome,
              releasedReference == materialReference else {
            throw IdentitiesRepositoryFailure.unavailable(scope: request.identity.scope)
        }
        try request.validate(at: MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds))
        var encoded = buffer.take()
        defer { if !encoded.isEmpty { encoded.resetBytes(in: 0..<encoded.count) } }
        let bundle: IdentityCertificateMaterialBundle
        do {
            bundle = try IdentityCertificateMaterialBundle(encoded: encoded)
        } catch {
            throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: request.operation, scope: request.identity.scope)
        }
        let actualCertificateID = CertificateID(
            digest: try SHA256Digest(bytes: Data(SHA256.hash(data: bundle.leafDER)))
        )
        guard actualCertificateID == binding.identity.certificate.certificateID,
              bundle.certificateID == actualCertificateID else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: request.operation, scope: request.identity.scope)
        }

        let after = try await inspect(request.identity)
        let completedAt = MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
        try request.validate(at: completedAt)
        guard after.identityID == binding.identity.identityID,
              after.revision == request.identity.identityRevision,
              after.scope == request.identity.scope,
              after.generations == request.identity.generations,
              after.certificate.certificateID == actualCertificateID else {
            throw IdentitiesRepositoryFailure.stale(operation: request.operation, scope: request.identity.scope)
        }
        return try IdentityCertificateMaterialRead(
            identity: request.identity,
            certificateID: actualCertificateID,
            leafDER: bundle.leafDER,
            issuerDER: bundle.issuerDER,
            chainDER: bundle.chainDER
        )
    }

    /// Releases the one read lease issued by this M06 operation. Cleanup has its own short,
    /// exact-release authorization so caller cancellation cannot strand an available lease.
    /// It starts only after `withBorrowedSecret` has returned, which drains its synchronous
    /// borrower before M17 can retire the lease.
    func releaseCertificateMaterialLease(_ lease: VaultBorrowLease) async throws -> VaultReceipt {
        guard let certificateVault,
              lease.borrower == .identities,
              lease.reference.owner == .identities,
              lease.reference.purpose == .identityCertificateMaterial,
              lease.reference.scope == lease.scope,
              lease.reference.generations == lease.generations else {
            throw IdentitiesRepositoryFailure.unavailable(scope: lease.scope)
        }
        let now = MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
        let cleanupDeadline: MonotonicDeadline
        do {
            cleanupDeadline = MonotonicDeadline(
                instant: try now.advanced(byNanoseconds: Self.certificateMaterialLeaseCleanupNanoseconds)
            )
        } catch {
            throw IdentitiesRepositoryFailure.make(.deadlineExceeded, operation: lease.operation, scope: lease.scope)
        }
        let authorization = try VaultScope(
            owner: .identities,
            operation: lease.operation,
            scope: lease.scope,
            generations: lease.generations,
            allowedActions: [.release],
            allowedPurposes: [.identityCertificateMaterial],
            deadline: cleanupDeadline
        )
        return try await Task.detached(priority: .utility) {
            try await certificateVault.vault(.release(lease), authorization: authorization)
        }.value
    }

    /// Reads an identity from its exact installation/account/team generation partition.
    /// Legacy report-only rows are retained and returned as unknown, non-authoritative metadata.
    public func read(
        identityID: IdentityID,
        scope: Scope,
        generations: ContextGenerations
    ) async throws -> IdentityRepositoryValue? {
        guard !Task.isCancelled else { throw IdentitiesRepositoryFailure.cancelled(scope: scope) }
        let value = try await readRaw(identityID: identityID, scope: scope, generations: generations)
        if Task.isCancelled { throw IdentitiesRepositoryFailure.cancelled(scope: scope) }
        guard let value else { return nil }
        switch value.record {
        case .identityKeyBinding(let binding):
            return IdentityRepositoryValue(
                report: try Self.nonAuthoritativePersistedReport(binding.identity, legacy: false),
                recordRevision: value.recordRevision,
                keyBindingState: .exactReferenceRecorded
            )
        case .identity(let legacy):
            return IdentityRepositoryValue(
                report: try Self.nonAuthoritativePersistedReport(legacy, legacy: true),
                recordRevision: value.recordRevision,
                keyBindingState: .legacyReferenceUnavailable
            )
        case nil:
            return nil
        default:
            throw IdentitiesRepositoryFailure.make(.integrityFailure, scope: scope)
        }
    }

    /// Creates or updates an exact identity/key-reference binding using the shared M17 CAS.
    /// `expectedIdentityRevision == nil` means create-only. A non-nil value must be advanced by
    /// exactly one, while the expected store revision fences every other owner write in the scope.
    public func save(
        _ binding: IdentityKeyBindingRecord,
        batchID: UUID,
        operation: OperationIdentity,
        expectedStoreRevision: StoreRevision,
        expectedIdentityRevision: IdentityRevision?,
        deadline: MonotonicDeadline
    ) async throws -> CommitReceipt {
        let report = binding.identity
        try validate(expectedStoreRevision, scope: report.scope, generations: report.generations, operation: operation)
        guard !Task.isCancelled else {
            throw IdentitiesRepositoryFailure.cancelled(operation: operation, scope: report.scope)
        }
        if let expectedIdentityRevision {
            let (next, overflow) = expectedIdentityRevision.rawValue.addingReportingOverflow(1)
            guard !overflow, report.revision.rawValue == next else {
                throw IdentitiesRepositoryFailure.stale(operation: operation, scope: report.scope)
            }
        }
        let current = try await readRaw(
            identityID: report.identityID, scope: report.scope, generations: report.generations
        )
        if Task.isCancelled { throw IdentitiesRepositoryFailure.cancelled(operation: operation, scope: report.scope) }
        try await requireCurrentStoreRevision(
            expectedStoreRevision, scope: report.scope, generations: report.generations, operation: operation
        )
        // Generic identity saves may preserve policy, but cannot create, erase or alter it.
        let priorPolicy: IdentityKeyExportPolicy?
        if case .identityKeyBinding(let prior)? = current?.record { priorPolicy = prior.exportPolicy } else { priorPolicy = nil }
        guard binding.exportPolicy == priorPolicy else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: report.scope)
        }
        var priorCertificateMaterialReference: SecretRef? = nil
        switch (expectedIdentityRevision, current?.record) {
        case (nil, nil):
            guard report.lifecycleStatus != .deleted else {
                throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: report.scope)
            }
        case (.some(let expected), .some(.identity(let value))) where value.revision == expected:
            guard Self.permitsBindingUpdate(
                from: value,
                priorKeyReference: nil,
                priorCertificateMaterialReference: nil,
                to: binding
            ) else {
                throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: report.scope)
            }
            priorCertificateMaterialReference = nil
        case (.some(let expected), .some(.identityKeyBinding(let value))) where value.identity.revision == expected:
            guard Self.permitsBindingUpdate(
                from: value.identity,
                priorKeyReference: value.keyReference,
                priorCertificateMaterialReference: value.certificateMaterialReference,
                to: binding
            ) else {
                throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: report.scope)
            }
            priorCertificateMaterialReference = value.certificateMaterialReference
        default:
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: report.scope)
        }
        if let proposedReference = binding.certificateMaterialReference,
           proposedReference != priorCertificateMaterialReference {
            try await validateProposedCertificateMaterial(
                proposedReference,
                identity: report,
                operation: operation,
                deadline: deadline
            )
        }
        let plan = try OwnerMutationPlan(
            id: batchID,
            owner: .identities,
            operation: operation,
            scope: report.scope,
            generations: report.generations,
            deadline: deadline,
            mutations: [.upsert(.identityKeyBinding(binding))]
        )
        if binding.certificateMaterialReference != nil {
            return try await store.commitIdentityCertificateMaterialMutation(
                plan,
                expectedRevision: expectedStoreRevision
            )
        }
        return try await store.commit(.ownerChanges(plan), expectedRevision: expectedStoreRevision)
    }

    /// A new association is not persisted on caller-supplied reference metadata alone. M06 reads
    /// the exact scoped M17 item, checks its bounded framing and leaf digest against the identity,
    /// and releases the exact lease before the CAS write.
    private func validateProposedCertificateMaterial(
        _ reference: SecretRef,
        identity: IdentityReport,
        operation: OperationIdentity,
        deadline: MonotonicDeadline
    ) async throws {
        guard let certificateVault else {
            throw IdentitiesRepositoryFailure.unavailable(scope: identity.scope)
        }
        try reference.validate(
            owner: .identities,
            purpose: .identityCertificateMaterial,
            scope: identity.scope,
            generations: identity.generations,
            protectionClass: .identityCertificateMaterial
        )
        let authorization = try VaultScope(
            owner: .identities,
            operation: operation,
            scope: identity.scope,
            generations: identity.generations,
            allowedActions: [.borrow, .release],
            allowedPurposes: [.identityCertificateMaterial],
            deadline: deadline
        )
        let receipt = try await certificateVault.vault(
            .borrow(reference, operation: operation, leaseDeadline: deadline),
            authorization: authorization
        )
        guard case .borrowed(let lease) = receipt.outcome else {
            throw IdentitiesRepositoryFailure.unavailable(scope: identity.scope)
        }
        let buffer = IdentityCertificateBytesBuffer()
        do {
            try await certificateVault.withBorrowedSecret(lease, authorization: authorization) { bytes in
                guard bytes.count <= IdentityCertificateMaterialBundle.maximumEncodedBytes,
                      let baseAddress = bytes.baseAddress else {
                    throw IdentitiesRepositoryFailure.invalid(operation: operation, scope: identity.scope)
                }
                buffer.set(Data(bytes: baseAddress, count: bytes.count))
            }
        } catch {
            _ = try? await releaseCertificateMaterialLease(lease)
            throw error
        }
        let release = try await releaseCertificateMaterialLease(lease)
        guard case .released(let releasedReference) = release.outcome,
              releasedReference == reference else {
            throw IdentitiesRepositoryFailure.unavailable(scope: identity.scope)
        }
        guard !Task.isCancelled else {
            throw IdentitiesRepositoryFailure.cancelled(operation: operation, scope: identity.scope)
        }
        guard !deadline.isExpired(at: MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)) else {
            throw IdentitiesRepositoryFailure.make(.deadlineExceeded, operation: operation, scope: identity.scope)
        }
        var encoded = buffer.take()
        defer { if !encoded.isEmpty { encoded.resetBytes(in: 0..<encoded.count) } }
        let bundle: IdentityCertificateMaterialBundle
        do {
            bundle = try IdentityCertificateMaterialBundle(encoded: encoded)
        } catch {
            throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: operation, scope: identity.scope)
        }
        let actualCertificateID = CertificateID(
            digest: try SHA256Digest(bytes: Data(SHA256.hash(data: bundle.leafDER)))
        )
        guard bundle.certificateID == actualCertificateID,
              actualCertificateID == identity.certificate.certificateID else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: operation, scope: identity.scope)
        }
    }

    /// Persists one owner-authorized M06 lifecycle transition in the existing M17 owner record
    /// lane. The original expected revisions and transition ID are part of the durable digest;
    /// exact retries reconcile the original receipt even after unrelated scoped writes.
    func persistLifecycleTransition(
        _ draft: IdentityLifecycleDraft,
        batchID: UUID,
        expectedStoreRevision: StoreRevision,
        expectedRecordRevision: UInt64?,
        deadline: MonotonicDeadline
    ) async throws -> IdentityLifecycleCommitReceipt {
        try validate(
            expectedStoreRevision,
            scope: draft.scope,
            generations: draft.generations,
            operation: draft.operation
        )
        guard draft.kind != .keyRetirement,
              !Task.isCancelled else {
            throw Task.isCancelled
                ? IdentitiesRepositoryFailure.cancelled(operation: draft.operation, scope: draft.scope)
                : IdentitiesRepositoryFailure.make(.userRejected, operation: draft.operation, scope: draft.scope)
        }

        let currentValue = try await readLifecycleRaw(
            operation: draft.operation, scope: draft.scope, generations: draft.generations
        )
        let currentStoreRevision = try await store.revision(
            for: draft.scope, generations: draft.generations
        )
        if Task.isCancelled {
            throw IdentitiesRepositoryFailure.cancelled(operation: draft.operation, scope: draft.scope)
        }

        let sequence: UInt64
        if let currentValue, currentValue.record.transitionID == draft.transitionID {
            sequence = currentValue.record.transitionSequence
        } else if let currentValue {
            guard let next = Self.increment(currentValue.record.transitionSequence) else {
                throw IdentitiesRepositoryFailure.invalid(operation: draft.operation, scope: draft.scope)
            }
            sequence = next
            guard Self.permitsLifecycleTransition(from: currentValue.record, to: draft) else {
                throw IdentitiesRepositoryFailure.make(.userRejected, operation: draft.operation, scope: draft.scope)
            }
        } else {
            guard expectedRecordRevision == nil else {
                throw IdentitiesRepositoryFailure.stale(operation: draft.operation, scope: draft.scope)
            }
            guard draft.state == .admitted else {
                throw IdentitiesRepositoryFailure.make(.userRejected, operation: draft.operation, scope: draft.scope)
            }
            sequence = 1
        }
        let committedStoreRevision = try expectedStoreRevision.successor()
        let record = try Self.makeLifecycleRecord(
            draft,
            sequence: sequence,
            expectedStoreRevision: expectedStoreRevision,
            expectedRecordRevision: expectedRecordRevision,
            batchID: batchID,
            committedStoreRevision: committedStoreRevision.value
        )

        if let currentValue,
           currentValue.record.transitionID == draft.transitionID {
            let expectedPriorRecord = sequence > 1 ? sequence - 1 : nil
            guard currentValue.record == record,
                  currentValue.recordRevision == sequence,
                  expectedPriorRecord == expectedRecordRevision,
                  currentValue.record.committedStoreRevision == committedStoreRevision.value,
                  currentStoreRevision.value >= currentValue.record.committedStoreRevision else {
                throw IdentitiesRepositoryFailure.make(.userRejected, operation: draft.operation, scope: draft.scope)
            }
            return IdentityLifecycleCommitReceipt(
                record: currentValue.record,
                recordRevision: currentValue.recordRevision,
                originalCommitRevision: committedStoreRevision,
                currentStoreRevision: currentStoreRevision,
                disposition: .reconciled
            )
        }

        guard currentStoreRevision == expectedStoreRevision,
              currentValue?.recordRevision == expectedRecordRevision else {
            if let reconciled = try await reconcileLifecycleIfCommitted(
                record,
                expectedRecordRevision: expectedRecordRevision,
                originalCommitRevision: committedStoreRevision,
                batchID: batchID,
                scope: draft.scope,
                generations: draft.generations
            ) {
                return reconciled
            }
            throw IdentitiesRepositoryFailure.stale(operation: draft.operation, scope: draft.scope)
        }
        do {
            try await validateLifecycleSubject(draft, currentStoreRevision: currentStoreRevision)
        } catch let failure as Failure where failure.code == .staleGeneration {
            if let reconciled = try await reconcileLifecycleIfCommitted(
                record,
                expectedRecordRevision: expectedRecordRevision,
                originalCommitRevision: committedStoreRevision,
                batchID: batchID,
                scope: draft.scope,
                generations: draft.generations
            ) {
                return reconciled
            }
            throw failure
        }
        let plan = try OwnerMutationPlan(
            id: batchID,
            owner: .identities,
            operation: draft.operation,
            scope: draft.scope,
            generations: draft.generations,
            deadline: deadline,
            mutations: [.upsert(.identityLifecycle(record))]
        )

        do {
            let commit: CommitReceipt
            if draft.kind == .pkcs12Import {
                commit = try await store.commitPKCS12LifecycleMutation(plan, expectedRevision: expectedStoreRevision)
            } else if draft.kind == .certificateAcquisition {
                commit = try await store.commitCertificateAcquisitionMutation(plan, expectedRevision: expectedStoreRevision)
            } else if [.portableExport, .protectedKeyCopy].contains(draft.kind) {
                commit = try await store.commitIdentityExportLifecycleMutation(plan, expectedRevision: expectedStoreRevision)
            } else {
                commit = try await store.commit(.ownerChanges(plan), expectedRevision: expectedStoreRevision)
            }
            if case .unknown = commit.disposition {
                return try await reconcileLifecycleCommit(
                    record,
                    expectedRecordRevision: expectedRecordRevision,
                    originalCommitRevision: committedStoreRevision,
                    batchID: batchID,
                    scope: draft.scope,
                    generations: draft.generations
                )
            }
            guard let resultingRevision = commit.resultingRevision,
                  resultingRevision == committedStoreRevision else {
                throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: draft.operation, scope: draft.scope)
            }
            return IdentityLifecycleCommitReceipt(
                record: record,
                recordRevision: sequence,
                originalCommitRevision: resultingRevision,
                currentStoreRevision: resultingRevision,
                disposition: .committed
            )
        } catch let failure as Failure where failure.code == .unknownOutcome {
            return try await reconcileLifecycleCommit(
                record,
                expectedRecordRevision: expectedRecordRevision,
                originalCommitRevision: committedStoreRevision,
                batchID: batchID,
                scope: draft.scope,
                generations: draft.generations
            )
        } catch let failure as Failure where failure.code == .staleGeneration {
            if let reconciled = try await reconcileLifecycleIfCommitted(
                record,
                expectedRecordRevision: expectedRecordRevision,
                originalCommitRevision: committedStoreRevision,
                batchID: batchID,
                scope: draft.scope,
                generations: draft.generations
            ) {
                return reconciled
            }
            throw failure
        }
    }

    /// Restores the durable latest M06 operation snapshot. It conveys recovery facts, never
    /// signing authority or permission to replay an external effect.
    func lifecycle(
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations
    ) async throws -> IdentityLifecycleCommitReceipt? {
        guard !Task.isCancelled else { throw IdentitiesRepositoryFailure.cancelled(operation: operation, scope: scope) }
        guard let value = try await readLifecycleRaw(operation: operation, scope: scope, generations: generations) else {
            return nil
        }
        let current = try await store.revision(for: scope, generations: generations)
        guard current.value >= value.record.committedStoreRevision else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        if Task.isCancelled { throw IdentitiesRepositoryFailure.cancelled(operation: operation, scope: scope) }
        return IdentityLifecycleCommitReceipt(
            record: value.record,
            recordRevision: value.recordRevision,
            originalCommitRevision: try StoreRevision(
                schemaID: schema.id,
                schemaVersion: schema.version,
                scope: scope,
                generations: generations,
                value: value.record.committedStoreRevision
            ),
            currentStoreRevision: current,
            disposition: .reconciled
        )
    }

    /// Persists an exact tombstone without releasing the referenced key. Physical removal and
    /// vault deletion remain separate, hold-gated owner operations.
    public func tombstone(
        identityID: IdentityID,
        scope: Scope,
        generations: ContextGenerations,
        expectedStoreRevision: StoreRevision,
        expectedRecordRevision: UInt64,
        batchID: UUID,
        operation: OperationIdentity,
        deadline: MonotonicDeadline,
        observedAt: Date
    ) async throws -> CommitReceipt {
        try validate(expectedStoreRevision, scope: scope, generations: generations, operation: operation)
        guard !Task.isCancelled else {
            throw IdentitiesRepositoryFailure.cancelled(operation: operation, scope: scope)
        }
        let currentValue = try await readRaw(identityID: identityID, scope: scope, generations: generations)
        if Task.isCancelled { throw IdentitiesRepositoryFailure.cancelled(operation: operation, scope: scope) }
        guard let current = currentValue,
              case .identityKeyBinding(let binding) = current.record else {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: scope)
        }

        if binding.identity.lifecycleStatus == .deleted {
            let currentLifecycle = try await readLifecycleRaw(
                operation: operation, scope: scope, generations: generations
            )
            guard let priorRecordRevision = Self.increment(expectedRecordRevision),
                  let originalInventoryRevision = Self.increment(expectedStoreRevision.value),
                  let committedRevision = try? expectedStoreRevision.successor(),
                  let currentLifecycle,
                  current.recordRevision == priorRecordRevision,
                  binding.identity.revision.rawValue == priorRecordRevision,
                  binding.identity.observedAt == observedAt,
                  currentLifecycle.record.kind == .keyRetirement,
                  currentLifecycle.record.state == .revoked,
                  currentLifecycle.record.subjectID == identityID.rawValue,
                  currentLifecycle.record.identityID == identityID,
                  currentLifecycle.record.identityRevision == binding.identity.revision.rawValue,
                  currentLifecycle.record.inventoryRevision == originalInventoryRevision,
                  currentLifecycle.record.keyReference == binding.keyReference,
                  currentLifecycle.record.terminalReceiptID == batchID,
                  currentLifecycle.record.commitBatchID == batchID,
                  currentLifecycle.record.transitionID == batchID,
                  currentLifecycle.record.committedStoreRevision == committedRevision.value,
                  currentLifecycle.recordRevision == 1 else {
                throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
            }
            let latestStoreRevision = try await store.revision(for: scope, generations: generations)
            guard latestStoreRevision.value >= committedRevision.value else {
                throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
            }
            return try CommitReceipt(
                batch: .ownerChanges(try tombstonePlan(
                    tombstone: binding,
                    lifecycle: currentLifecycle.record,
                    scope: scope,
                    generations: generations,
                    deadline: deadline,
                    batchID: batchID,
                    operation: operation
                )),
                expectedRevision: expectedStoreRevision,
                resultingRevision: committedRevision,
                disposition: .committed
            )
        }

        try await requireCurrentStoreRevision(
            expectedStoreRevision, scope: scope, generations: generations, operation: operation
        )
        guard current.recordRevision == expectedRecordRevision,
              binding.identity.lifecycleStatus != .deleted else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }
        guard try await readLifecycleRaw(operation: operation, scope: scope, generations: generations) == nil else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }
        let (nextRevision, overflow) = binding.identity.revision.rawValue.addingReportingOverflow(1)
        guard !overflow else { throw IdentitiesRepositoryFailure.invalid(operation: operation, scope: scope) }
        let nextStoreRevision = try expectedStoreRevision.successor()
        guard let inventoryRevision = Self.increment(expectedStoreRevision.value) else {
            throw IdentitiesRepositoryFailure.invalid(operation: operation, scope: scope)
        }
        let prior = binding.identity
        let tombstone = try IdentityReport(
            identityID: prior.identityID,
            signingKey: prior.signingKey,
            keyOwner: prior.keyOwner,
            scope: prior.scope,
            generations: prior.generations,
            revision: IdentityRevision(rawValue: nextRevision),
            lifecycleStatus: .deleted,
            keyAvailability: .unknown,
            keyCorrespondence: .unknown,
            certificate: prior.certificate,
            profileMembership: prior.profileMembership,
            observedAt: observedAt
        )
        let terminalBinding = try IdentityKeyBindingRecord(
            identity: tombstone,
            keyReference: binding.keyReference,
            certificateMaterialReference: binding.certificateMaterialReference,
            exportPolicy: binding.exportPolicy
        )
        let lifecycleDraft = IdentityLifecycleDraft(
            operation: operation,
            kind: .keyRetirement,
            state: .revoked,
            subjectID: identityID.rawValue,
            identityID: identityID,
            identityRevision: nextRevision,
            inventoryRevision: inventoryRevision,
            scope: scope,
            generations: generations,
            keyReference: binding.keyReference,
            protectedFile: nil,
            purpose: nil,
            format: nil,
            destination: nil,
            recipientID: nil,
            consentRequestID: nil,
            leaseID: nil,
            terminalReceiptID: batchID,
            transitionID: batchID
        )
        let lifecycleRecord = try Self.makeLifecycleRecord(
            lifecycleDraft,
            sequence: 1,
            expectedStoreRevision: expectedStoreRevision,
            expectedRecordRevision: nil,
            batchID: batchID,
            committedStoreRevision: nextStoreRevision.value
        )
        let plan = try OwnerMutationPlan(
            id: batchID,
            owner: .identities,
            operation: operation,
            scope: scope,
            generations: generations,
            deadline: deadline,
            mutations: [
                .upsert(.identityKeyBinding(terminalBinding)),
                .upsert(.identityLifecycle(lifecycleRecord))
            ]
        )
        do {
            let receipt: CommitReceipt
            if terminalBinding.certificateMaterialReference != nil {
                receipt = try await store.commitIdentityCertificateMaterialMutation(
                    plan,
                    expectedRevision: expectedStoreRevision
                )
            } else {
                receipt = try await store.commit(.ownerChanges(plan), expectedRevision: expectedStoreRevision)
            }
            switch receipt.disposition {
            case .committed:
                guard receipt.resultingRevision == nextStoreRevision else {
                    throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
                }
                return receipt
            case .unknown:
                return try await reconcileTombstoneCommit(
                    plan: plan,
                    terminalBinding: terminalBinding,
                    lifecycleRecord: lifecycleRecord,
                    expectedStoreRevision: expectedStoreRevision,
                    expectedIdentityRecordRevision: expectedRecordRevision,
                    scope: scope,
                    generations: generations
                )
            }
        } catch let failure as Failure where failure.code == .unknownOutcome {
            return try await reconcileTombstoneCommit(
                plan: plan,
                terminalBinding: terminalBinding,
                lifecycleRecord: lifecycleRecord,
                expectedStoreRevision: expectedStoreRevision,
                expectedIdentityRecordRevision: expectedRecordRevision,
                scope: scope,
                generations: generations
            )
        }
    }

    /// Removes an exact row only at the expected owner record revision. M17 checks the protected
    /// physical-resource reservation index before committing the removal.
    public func remove(
        identityID: IdentityID,
        scope: Scope,
        generations: ContextGenerations,
        expectedStoreRevision: StoreRevision,
        expectedRecordRevision: UInt64,
        expectedIdentityRevision: IdentityRevision,
        batchID: UUID,
        operation: OperationIdentity,
        deadline: MonotonicDeadline
    ) async throws -> CommitReceipt {
        try validate(expectedStoreRevision, scope: scope, generations: generations, operation: operation)
        guard !Task.isCancelled else {
            throw IdentitiesRepositoryFailure.cancelled(operation: operation, scope: scope)
        }
        let currentValue = try await readRaw(identityID: identityID, scope: scope, generations: generations)
        if Task.isCancelled { throw IdentitiesRepositoryFailure.cancelled(operation: operation, scope: scope) }
        guard let current = currentValue,
              let report = Self.report(from: current.record),
              report.revision == expectedIdentityRevision,
              current.recordRevision == expectedRecordRevision else {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: scope)
        }
        try await requireCurrentStoreRevision(
            expectedStoreRevision, scope: scope, generations: generations, operation: operation
        )
        guard case .identityKeyBinding = current.record, report.lifecycleStatus == .deleted else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }
        guard case .identityKeyBinding(let binding) = current.record else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }
        guard binding.certificateMaterialReference == nil else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }
        let recoveryRevision = try await store.recoveryStoreRevision(schema: schema)
        let recoverySnapshot = try await store.identityRecoveryInventorySnapshot(
            scope: scope,
            expectedRevision: recoveryRevision,
            schema: schema
        )
        guard recoverySnapshot.issue == nil else {
            throw IdentitiesRepositoryFailure.unavailable(scope: scope)
        }
        for entry in recoverySnapshot.lifecycleEntries {
            try validatePersistedLifecycleRecord(entry.record, recordRevision: entry.recordRevision)
        }
        let retirementEvidence = recoverySnapshot.lifecycleEntries.filter { entry in
            entry.record.kind == .keyRetirement
                && entry.record.state == .revoked
                && entry.record.identityID == identityID
                && entry.record.identityRevision == report.revision.rawValue
                && entry.record.keyReference == binding.keyReference
                && entry.record.scope == scope
                && entry.record.generations == generations
                && entry.record.terminalReceiptID == entry.record.commitBatchID
                && entry.record.commitBatchID == entry.record.transitionID
                && entry.ownerRevision.value >= entry.record.committedStoreRevision
        }
        let pendingKeyOwnership = recoverySnapshot.lifecycleEntries.contains { entry in
            entry.record.keyReference == binding.keyReference
                && entry.record.state != .cleaned
                && !(entry.record.kind == .keyRetirement && entry.record.state == .revoked)
        }
        guard retirementEvidence.count == 1, !pendingKeyOwnership else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }
        try await requireCurrentStoreRevision(
            expectedStoreRevision, scope: scope, generations: generations, operation: operation
        )
        let plan = try OwnerMutationPlan(
            id: batchID,
            owner: .identities,
            operation: operation,
            scope: scope,
            generations: generations,
            deadline: deadline,
            mutations: [.remove(.identity(identityID), expectedRecordRevision: expectedRecordRevision)]
        )
        return try await store.commit(.ownerChanges(plan), expectedRevision: expectedStoreRevision)
    }

    /// Returns deterministic, bounded pages from one atomically read scope revision. A legacy,
    /// unsupported or corrupt row keeps the terminal page incomplete; it never becomes a clean
    /// empty inventory or a positive key-availability assertion.
    public func enumerate(_ request: IdentityInventoryRequest) async throws -> IdentityInventoryPage {
        if Task.isCancelled { throw IdentitiesRepositoryFailure.cancelled(scope: request.scope) }
        let snapshot = try await store.identityInventorySnapshot(scope: request.scope, generations: request.generations)
        if Task.isCancelled { throw IdentitiesRepositoryFailure.cancelled(scope: request.scope) }
        let (inventoryValue, overflow) = snapshot.revision.value.addingReportingOverflow(1)
        guard !overflow, let inventoryRevision = try? IdentityInventoryRevision(rawValue: inventoryValue) else {
            throw IdentitiesRepositoryFailure.unavailable(scope: request.scope)
        }
        let references = try snapshot.entries.map { entry in
            try IdentityReference(
                identityID: entry.report.identityID,
                scope: request.scope,
                generations: request.generations,
                inventoryRevision: inventoryRevision,
                identityRevision: entry.report.revision
            )
        }
        let startIndex: Int
        if let cursor = request.after {
            guard cursor.scope == request.scope,
                  cursor.generations == request.generations,
                  cursor.inventoryRevision == inventoryRevision,
                  let previousIndex = references.firstIndex(where: { $0.identityID == cursor.lastIdentityID }),
                  UInt64(previousIndex + 1) == cursor.scannedCount else {
                throw IdentitiesRepositoryFailure.stale(scope: request.scope)
            }
            startIndex = previousIndex + 1
        } else {
            startIndex = 0
        }
        let pageCount = min(IdentityInventoryPage.capacity, references.count - startIndex)
        let endIndex = startIndex + pageCount
        let entries = Array(references[startIndex..<endIndex])
        let priorScanned = request.after?.scannedCount ?? 0
        let (scannedCount, countOverflow) = priorScanned.addingReportingOverflow(UInt64(entries.count))
        guard !countOverflow else { throw IdentitiesRepositoryFailure.invalid(scope: request.scope) }
        let end: IdentityInventoryPageEnd
        if endIndex < references.count, let last = entries.last {
            end = .next(try IdentityInventoryCursor(
                id: UUID(), scope: request.scope, generations: request.generations,
                inventoryRevision: inventoryRevision, scannedCount: scannedCount,
                lastIdentityID: last.identityID
            ))
        } else if let issue = snapshot.issue {
            end = .incomplete(issue)
        } else {
            end = .complete(IdentityInventoryAttestation(
                id: UUID(), scope: request.scope, generations: request.generations,
                inventoryRevision: inventoryRevision, scannedCount: scannedCount
            ))
        }
        return try IdentityInventoryPage(
            request: request, inventoryRevision: inventoryRevision, entries: entries, end: end
        )
    }

    /// Inspects an exact page selection. The scope revision is rechecked after the asynchronous
    /// store read; this returns owner metadata only and does not authorize signing or export.
    public func inspect(_ reference: IdentityReference) async throws -> IdentityReport {
        if Task.isCancelled {
            throw IdentitiesRepositoryFailure.cancelled(scope: reference.scope)
        }
        let inventory = try await store.identityInventorySnapshot(
            scope: reference.scope, generations: reference.generations
        )
        if Task.isCancelled { throw IdentitiesRepositoryFailure.cancelled(scope: reference.scope) }
        let (currentInventoryValue, overflow) = inventory.revision.value.addingReportingOverflow(1)
        guard !overflow, currentInventoryValue == reference.inventoryRevision.rawValue else {
            throw IdentitiesRepositoryFailure.stale(scope: reference.scope)
        }
        guard let entry = inventory.entries.first(where: { $0.report.identityID == reference.identityID }),
              entry.report.revision == reference.identityRevision else {
            throw IdentitiesRepositoryFailure.stale(scope: reference.scope)
        }
        if Task.isCancelled { throw IdentitiesRepositoryFailure.cancelled(scope: reference.scope) }
        return try Self.nonAuthoritativePersistedReport(entry.report, legacy: entry.keyReference == nil)
    }

    /// Enumerates exact signing-key and lifecycle-bound identity-file references from the durable
    /// M06 owner rows. Legacy, corrupt, and unsupported rows keep coverage incomplete.
    public func inventory(
        _ request: RecoveryInventoryRequest
    ) async throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        guard !Task.isCancelled else {
            throw IdentitiesRepositoryFailure.cancelled(scope: request.query.view.revision.scope)
        }
        let partition: RecoveryPartition
        switch request.query.target {
        case .owner(let value): partition = value
        default:
            return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unsupportedFamily))
        }
        let supportedPartition: Bool
        switch (partition.family, partition.storage) {
        case (.signingKeys, .vault), (.identityFiles, .files): supportedPartition = true
        default: supportedPartition = false
        }
        guard partition.owner == .identities, supportedPartition else {
            return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unsupportedFamily))
        }
        if let cursor = request.after,
           cursor.inventoryRevision != request.query.view.revision.value {
            throw IdentitiesRepositoryFailure.stale(scope: partition.scope)
        }

        let snapshot = try await store.identityRecoveryInventorySnapshot(
            scope: partition.scope,
            expectedRevision: request.query.view.revision,
            schema: schema
        )
        guard !Task.isCancelled else { throw IdentitiesRepositoryFailure.cancelled(scope: partition.scope) }
        for entry in snapshot.lifecycleEntries {
            try validatePersistedLifecycleRecord(entry.record, recordRevision: entry.recordRevision)
        }
        let unsortedReferences: [RecoveryOwnerReference]
        switch partition.family {
        case .signingKeys:
            let committed = try snapshot.entries.compactMap { entry -> RecoveryOwnerReference? in
                guard let keyReference = entry.keyReference else { return nil }
                let namespace = VaultNamespaceBinding.signingKeyFingerprint(
                    entry.report.signingKey.publicKeyFingerprint
                )
                let digest = try ScopedVault.recoveryNamespaceDigest(for: namespace)
                let resource = try RecoveryResource(
                    partition: partition,
                    reference: .vault(keyReference, namespaceDigest: digest)
                )
                let source: RecoveryOwnerReference.Source = entry.report.lifecycleStatus == .deleted
                    ? .retained(.identity(entry.report.identityID))
                    : .committed(.identity(entry.report.identityID))
                return try RecoveryOwnerReference(
                    resource: resource,
                    holder: .identities,
                    source: source,
                    committedRevision: entry.ownerRevision
                )
            }
            let staged = try snapshot.lifecycleEntries.compactMap { entry -> RecoveryOwnerReference? in
                let record = entry.record
                guard record.state != .cleaned, record.state != .terminalConfirmed,
                      let key = record.keyReference,
                      let fingerprint = record.importBinding?.signingKey.publicKeyFingerprint ?? record.acquisitionBinding?.fingerprint,
                      key.scope == partition.scope else { return nil }
                let digest = try ScopedVault.recoveryNamespaceDigest(
                    for: .signingKeyFingerprint(fingerprint)
                )
                let resource = try RecoveryResource(partition: partition, reference: .vault(key, namespaceDigest: digest))
                return try RecoveryOwnerReference(resource: resource, holder: .identities,
                    source: .pendingRecovery(record.operation), committedRevision: entry.ownerRevision)
            }
            unsortedReferences = committed + staged
        case .identityFiles where partition.storage == .vault:
            let namespaceDigest = try ScopedVault.recoveryNamespaceDigestForUnnamespacedReference()
            let committed = try snapshot.entries.compactMap { entry -> RecoveryOwnerReference? in
                guard let reference = entry.certificateMaterialReference,
                      reference.scope == partition.scope else { return nil }
                let resource = try RecoveryResource(
                    partition: partition,
                    reference: .vault(reference, namespaceDigest: namespaceDigest)
                )
                return try RecoveryOwnerReference(
                    resource: resource,
                    holder: .identities,
                    source: .committed(.identity(entry.report.identityID)),
                    committedRevision: entry.ownerRevision
                )
            }
            let staged = try snapshot.lifecycleEntries.compactMap { entry -> RecoveryOwnerReference? in
                let record = entry.record
                guard record.state != .cleaned, record.state != .terminalConfirmed,
                      let reference = record.importBinding?.certificateReference ?? record.acquisitionBinding?.certificateReference,
                      reference.scope == partition.scope else { return nil }
                let resource = try RecoveryResource(partition: partition,
                    reference: .vault(reference, namespaceDigest: namespaceDigest))
                return try RecoveryOwnerReference(resource: resource, holder: .identities,
                    source: .pendingRecovery(record.operation), committedRevision: entry.ownerRevision)
            }
            unsortedReferences = committed + staged
        case .identityFiles:
            guard case .files(let rootID) = partition.storage else {
                return try RecoveryInventoryPage(
                    request: request, entries: [], end: .incomplete(.unsupportedFamily)
                )
            }
            unsortedReferences = try snapshot.lifecycleEntries.compactMap { entry in
                let record = entry.record
                guard record.state != .cleaned,
                      let file = record.protectedFile,
                      file.rootID == rootID,
                      file.scope == partition.scope else { return nil }
                let resource = try RecoveryResource(partition: partition, reference: .file(file))
                return try RecoveryOwnerReference(
                    resource: resource,
                    holder: .identities,
                    source: .committed(.identityLifecycle(record.operation)),
                    committedRevision: entry.ownerRevision
                )
            }
        default:
            return try RecoveryInventoryPage(
                request: request, entries: [], end: .incomplete(.unsupportedFamily)
            )
        }
        let references = try unsortedReferences
            .map { (try RecoveryOwnerInventoryOrdering.fingerprint($0), $0) }
            .sorted { $0.0 < $1.0 }
            .map(\.1)

        let scannedBefore = request.after?.scannedCount ?? 0
        guard scannedBefore <= UInt64(references.count) else {
            throw IdentitiesRepositoryFailure.stale(scope: partition.scope)
        }
        let start = Int(scannedBefore)
        let pageCount = min(RecoveryInventoryPage<RecoveryOwnerReference>.capacity, references.count - start)
        let endIndex = start + pageCount
        let page = Array(references[start..<endIndex])
        if let issue = snapshot.issue {
            return try RecoveryInventoryPage(
                request: request,
                entries: page,
                end: .incomplete(Self.recoveryIssue(issue))
            )
        }

        let (scanned, overflow) = scannedBefore.addingReportingOverflow(UInt64(page.count))
        guard !overflow else { throw IdentitiesRepositoryFailure.invalid(scope: partition.scope) }
        if endIndex < references.count {
            let cursor = try RecoveryInventoryCursor(
                id: UUID(),
                query: request.query,
                scannedCount: scanned,
                inventoryRevision: snapshot.revision.value
            )
            return try RecoveryInventoryPage(request: request, entries: page, end: .next(cursor))
        }
        // M06 records let recovery name exact protected files that it has persisted, but they
        // are not a scope-wide witness that every historical file or transfer is represented.
        // Keep those references visible while withholding a complete inventory attestation
        // until an authoritative file-coverage producer exists.
        if partition.family == .identityFiles && partition.storage != .vault {
            return try RecoveryInventoryPage(
                request: request,
                entries: page,
                end: .incomplete(.unsupportedFamily)
            )
        }
        let attestation = RecoveryInventoryAttestation(
            id: UUID(),
            query: request.query,
            inventoryRevision: snapshot.revision.value,
            scannedCount: scanned
        )
        return try RecoveryInventoryPage(request: request, entries: page, end: .complete(attestation))
    }

    /// M06 never authorizes M17's generic destructive cleanup dispatch. Key retirement and
    /// protected-file cleanup remain separate owner workflows with their own exact evidence.
    public func approveCleanup(
        _ proposal: ResourceCleanupProposal,
        proposed: ResourceCleanupReceipt,
        deadline: MonotonicDeadline
    ) async throws -> ResourceCleanupOwnerApprovalResult {
        .declined
    }

    public func revokeCleanup(_ expected: ResourceCleanupReceipt) async throws -> ResourceCleanupReceipt {
        throw IdentitiesRepositoryFailure.unavailable(
            scope: expected.identity.resource.key.partition.scope
        )
    }

    /// Only a durable deleted identity with the exact key reference can release an M06 key hold.
    /// The M17 recovery transaction persists its revision-bound approval/receipt. Unknown,
    /// legacy, shared-active, file-transfer, and mismatched-namespace cases remain unavailable.
    public func authorizeHoldResolution(
        _ request: RecoveryHoldResolutionRequest
    ) async throws -> RecoveryHoldResolutionApproval {
        let scope = request.resource.key.partition.scope
        guard !Task.isCancelled else {
            throw IdentitiesRepositoryFailure.cancelled(scope: scope)
        }
        guard request.owner == .identities,
              request.resource.key.partition.family == .signingKeys,
              request.resource.key.partition.storage == .vault,
              case .operation(let operation) = request.subject,
              case .vault(let requestedReference, let requestedNamespaceDigest) = request.resource.reference,
              request.resource.key.id == requestedReference.id,
              request.resource.generations == requestedReference.generations,
              requestedReference.owner == .identities,
              requestedReference.purpose == .signingKey,
              requestedReference.protectionClass == .signingKey,
              requestedReference.scope == scope else {
            throw IdentitiesRepositoryFailure.make(.userRejected, scope: scope)
        }

        let snapshot = try await store.identityRecoveryInventorySnapshot(
            scope: scope,
            expectedRevision: request.expectedStoreRevision,
            schema: schema
        )
        guard !Task.isCancelled else { throw IdentitiesRepositoryFailure.cancelled(scope: scope) }
        guard snapshot.issue == nil else {
            throw IdentitiesRepositoryFailure.unavailable(scope: scope)
        }

        let matches = snapshot.entries.filter { $0.keyReference == requestedReference }
        guard !matches.isEmpty else {
            throw IdentitiesRepositoryFailure.make(.userRejected, scope: scope)
        }
        let fingerprints = Set(matches.map { $0.report.signingKey.publicKeyFingerprint })
        guard fingerprints.count == 1,
              matches.allSatisfy({ $0.report.lifecycleStatus == .deleted }),
              let fingerprint = fingerprints.first else {
            throw IdentitiesRepositoryFailure.make(.userRejected, scope: scope)
        }
        let lifecycleMatches = snapshot.lifecycleEntries.filter { entry in
            entry.record.operation == operation
                && entry.record.kind == .keyRetirement
                && entry.record.state == .revoked
                && entry.record.scope == scope
                && entry.record.generations == requestedReference.generations
                && entry.record.identityID.map({ identityID in
                    matches.contains(where: {
                        $0.report.identityID == identityID
                            && $0.report.revision.rawValue == entry.record.identityRevision
                            && $0.keyReference == requestedReference
                    })
                }) == true
                && entry.record.keyReference == requestedReference
                && entry.record.terminalReceiptID == entry.record.commitBatchID
                && entry.record.transitionID == entry.record.commitBatchID
                && entry.ownerRevision.value >= entry.record.committedStoreRevision
        }
        guard lifecycleMatches.count == 1,
              let lifecycle = lifecycleMatches.first else {
            throw IdentitiesRepositoryFailure.make(.userRejected, scope: scope)
        }
        try validatePersistedLifecycleRecord(lifecycle.record, recordRevision: lifecycle.recordRevision)
        let expectedNamespaceDigest = try ScopedVault.recoveryNamespaceDigest(
            for: .signingKeyFingerprint(fingerprint)
        )
        guard expectedNamespaceDigest == requestedNamespaceDigest else {
            throw IdentitiesRepositoryFailure.make(.userRejected, scope: scope)
        }
        return try RecoveryHoldResolutionApproval(request: request, approvingOwner: .identities)
    }

    private func readRaw(
        identityID: IdentityID,
        scope: Scope,
        generations: ContextGenerations
    ) async throws -> (record: OwnerStoreRecord?, recordRevision: UInt64)? {
        guard let read = try await store.readHistorical(
            owner: .identities, key: .identity(identityID), scope: scope, generations: generations
        ) else { return nil }
        return (try read.valueForCurrentWork(), read.recordRevision)
    }

    private func validate(
        _ revision: StoreRevision,
        scope: Scope,
        generations: ContextGenerations,
        operation: OperationIdentity
    ) throws {
        guard revision.schemaID == schema.id,
              revision.schemaVersion == schema.version,
              revision.scope == scope,
              revision.generations == generations else {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: scope)
        }
    }

    private func requireCurrentStoreRevision(
        _ expected: StoreRevision,
        scope: Scope,
        generations: ContextGenerations,
        operation: OperationIdentity
    ) async throws {
        let current = try await store.revision(for: scope, generations: generations)
        if Task.isCancelled { throw IdentitiesRepositoryFailure.cancelled(operation: operation, scope: scope) }
        guard current == expected else {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: scope)
        }
    }

    private func tombstonePlan(
        tombstone: IdentityKeyBindingRecord,
        lifecycle: IdentityLifecycleRecord,
        scope: Scope,
        generations: ContextGenerations,
        deadline: MonotonicDeadline,
        batchID: UUID,
        operation: OperationIdentity
    ) throws -> OwnerMutationPlan {
        guard lifecycle.kind == .keyRetirement,
              lifecycle.state == .revoked,
              lifecycle.operation == operation,
              lifecycle.scope == scope,
              lifecycle.generations == generations,
              lifecycle.commitBatchID == batchID,
              lifecycle.keyReference == tombstone.keyReference else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        return try OwnerMutationPlan(
            id: batchID,
            owner: .identities,
            operation: operation,
            scope: scope,
            generations: generations,
            deadline: deadline,
            mutations: [
                .upsert(.identityKeyBinding(tombstone)),
                .upsert(.identityLifecycle(lifecycle))
            ]
        )
    }

    private func reconcileTombstoneCommit(
        plan: OwnerMutationPlan,
        terminalBinding: IdentityKeyBindingRecord,
        lifecycleRecord: IdentityLifecycleRecord,
        expectedStoreRevision: StoreRevision,
        expectedIdentityRecordRevision: UInt64,
        scope: Scope,
        generations: ContextGenerations
    ) async throws -> CommitReceipt {
        let nextIdentityRecordRevision = Self.increment(expectedIdentityRecordRevision)
        let committedRevision: StoreRevision
        do {
            committedRevision = try expectedStoreRevision.successor()
            guard nextIdentityRecordRevision != nil,
                  let persistedIdentity = try await readRaw(
                    identityID: terminalBinding.identity.identityID,
                    scope: scope,
                    generations: generations
                  ),
                  persistedIdentity.recordRevision == nextIdentityRecordRevision,
                  persistedIdentity.record == .identityKeyBinding(terminalBinding),
                  let persistedLifecycle = try await readLifecycleRaw(
                    operation: lifecycleRecord.operation,
                    scope: scope,
                    generations: generations
                  ),
                  persistedLifecycle.recordRevision == 1,
                  persistedLifecycle.record == lifecycleRecord,
                  persistedLifecycle.record.commitBatchID == plan.id else {
                throw IdentitiesRepositoryFailure.make(.unknownOutcome, operation: plan.operation, scope: scope)
            }
            let currentRevision = try await store.revision(for: scope, generations: generations)
            guard currentRevision.value >= committedRevision.value else {
                throw IdentitiesRepositoryFailure.make(.unknownOutcome, operation: plan.operation, scope: scope)
            }
            return try CommitReceipt(
                batch: .ownerChanges(plan),
                expectedRevision: expectedStoreRevision,
                resultingRevision: committedRevision,
                disposition: .committed
            )
        } catch let failure as Failure where failure.code == .unknownOutcome {
            throw failure
        } catch {
            throw IdentitiesRepositoryFailure.make(.unknownOutcome, operation: plan.operation, scope: scope)
        }
    }

    private func readLifecycleRaw(
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations
    ) async throws -> (record: IdentityLifecycleRecord, recordRevision: UInt64)? {
        guard schema.version >= PrivateStore.identityLifecycleWriterSchemaVersion else {
            throw IdentitiesRepositoryFailure.unavailable(scope: scope)
        }
        guard let read = try await store.readHistorical(
            owner: .identities,
            key: .identityLifecycle(operation),
            scope: scope,
            generations: generations
        ) else { return nil }
        guard case .identityLifecycle(let record) = try read.valueForCurrentWork(),
              record.operation == operation,
              record.scope == scope,
              record.generations == generations else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        try validatePersistedLifecycleRecord(record, recordRevision: read.recordRevision)
        return (record, read.recordRevision)
    }

    private func validatePersistedLifecycleRecord(
        _ record: IdentityLifecycleRecord,
        recordRevision: UInt64
    ) throws {
        guard record.transitionSequence == recordRevision else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: record.operation, scope: record.scope)
        }
        let (expectedStoreValue, storeUnderflow) = record.committedStoreRevision.subtractingReportingOverflow(1)
        guard !storeUnderflow else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: record.operation, scope: record.scope)
        }
        let expectedRecordRevision: UInt64?
        if record.transitionSequence == 1 {
            expectedRecordRevision = nil
        } else {
            expectedRecordRevision = record.transitionSequence - 1
        }
        let expectedStoreRevision = try StoreRevision(
            schemaID: schema.id,
            schemaVersion: schema.version,
            scope: record.scope,
            generations: record.generations,
            value: expectedStoreValue
        )
        let regenerated = try Self.makeLifecycleRecord(
            Self.lifecycleDraft(from: record),
            sequence: record.transitionSequence,
            expectedStoreRevision: expectedStoreRevision,
            expectedRecordRevision: expectedRecordRevision,
            batchID: record.commitBatchID,
            committedStoreRevision: record.committedStoreRevision
        )
        guard regenerated == record else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: record.operation, scope: record.scope)
        }
    }

    private func validateLifecycleSubject(
        _ draft: IdentityLifecycleDraft,
        currentStoreRevision: StoreRevision
    ) async throws {
        guard draft.kind != .keyRetirement,
              draft.subjectID != Self.zeroUUID,
              draft.identityID.map({ $0.rawValue == draft.subjectID }) ?? true else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: draft.operation, scope: draft.scope)
        }
        // These transitions record an observed handoff or clean its exact output. They cannot
        // authorize another handoff. An unrelated later write must not erase the evidence of an
        // already submitted effect. The transition graph and immutable bindings are checked by
        // persistLifecycleTransition before this method is called.
        if [.portableExport, .protectedKeyCopy].contains(draft.kind),
           [.terminalConfirmed, .outcomeUnknown, .outcomePartial, .refused, .cleanupPending, .cleaned].contains(draft.state) {
            guard let prior = try await readLifecycleRaw(operation: draft.operation, scope: draft.scope,
                    generations: draft.generations),
                  prior.record.kind == draft.kind, prior.record.protectedFile != nil,
                  prior.record.committedStoreRevision <= currentStoreRevision.value,
                  Self.permitsLifecycleTransition(from: prior.record, to: draft) else {
                throw IdentitiesRepositoryFailure.stale(operation: draft.operation, scope: draft.scope)
            }
            return
        }
        if let identityID = draft.identityID {
            guard let identityRevision = draft.identityRevision,
                  let inventoryRevision = draft.inventoryRevision,
                  let expectedInventoryRevision = Self.increment(currentStoreRevision.value),
                  draft.keyReference != nil else {
                throw IdentitiesRepositoryFailure.stale(operation: draft.operation, scope: draft.scope)
            }
            if [.portableExport, .protectedKeyCopy].contains(draft.kind), draft.state != .admitted {
                guard let prior = try await readLifecycleRaw(operation: draft.operation, scope: draft.scope,
                    generations: draft.generations), prior.record.inventoryRevision == inventoryRevision,
                    prior.record.committedStoreRevision == currentStoreRevision.value else {
                    throw IdentitiesRepositoryFailure.stale(operation: draft.operation, scope: draft.scope)
                }
            } else if inventoryRevision != expectedInventoryRevision {
                throw IdentitiesRepositoryFailure.stale(operation: draft.operation, scope: draft.scope)
            }
            guard let current = try await readRaw(
                identityID: identityID,
                scope: draft.scope,
                generations: draft.generations
            ),
            case .identityKeyBinding(let binding) = current.record,
            binding.identity.revision.rawValue == identityRevision,
            binding.keyReference == draft.keyReference,
            binding.identity.lifecycleStatus != .deleted else {
                throw IdentitiesRepositoryFailure.stale(operation: draft.operation, scope: draft.scope)
            }
            try await requireCurrentStoreRevision(
                currentStoreRevision,
                scope: draft.scope,
                generations: draft.generations,
                operation: draft.operation
            )
        } else {
            guard draft.protectedFile?.id == draft.subjectID || draft.keyReference?.id == draft.subjectID else {
                throw IdentitiesRepositoryFailure.make(.userRejected, operation: draft.operation, scope: draft.scope)
            }
        }

        if draft.kind == .protectedIdentityFile,
           [.resourceOwned, .terminalConfirmed, .outcomeUnknown, .outcomePartial,
            .cleanupPending, .cleaned].contains(draft.state),
           draft.protectedFile == nil {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: draft.operation, scope: draft.scope)
        }
        if draft.protectedFile != nil, draft.state == .admitted {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: draft.operation, scope: draft.scope)
        }
    }

    private func reconcileLifecycleCommit(
        _ expected: IdentityLifecycleRecord,
        expectedRecordRevision: UInt64?,
        originalCommitRevision: StoreRevision,
        batchID: UUID,
        scope: Scope,
        generations: ContextGenerations
    ) async throws -> IdentityLifecycleCommitReceipt {
        let expectedSequence: UInt64?
        if let expectedRecordRevision {
            expectedSequence = Self.increment(expectedRecordRevision)
        } else {
            expectedSequence = 1
        }
        do {
            guard expectedSequence != nil,
                  let current = try await readLifecycleRaw(
                    operation: expected.operation,
                    scope: scope,
                    generations: generations
                  ),
                  current.record == expected,
                  current.recordRevision == expected.transitionSequence,
                  current.record.commitBatchID == batchID,
                  current.record.committedStoreRevision == originalCommitRevision.value,
                  current.record.transitionSequence == expectedSequence else {
                throw IdentitiesRepositoryFailure.make(.unknownOutcome, operation: expected.operation, scope: scope)
            }
            let currentStoreRevision = try await store.revision(for: scope, generations: generations)
            guard currentStoreRevision.value >= originalCommitRevision.value else {
                throw IdentitiesRepositoryFailure.make(.unknownOutcome, operation: expected.operation, scope: scope)
            }
            return IdentityLifecycleCommitReceipt(
                record: current.record,
                recordRevision: current.recordRevision,
                originalCommitRevision: originalCommitRevision,
                currentStoreRevision: currentStoreRevision,
                disposition: .reconciled
            )
        } catch let failure as Failure where failure.code == .unknownOutcome {
            throw failure
        } catch {
            throw IdentitiesRepositoryFailure.make(.unknownOutcome, operation: expected.operation, scope: scope)
        }
    }

    /// Resolves the loser side of a concurrent exact CAS attempt. The caller must supply the
    /// complete request reconstructed from its original expected revisions; an operation or
    /// transition ID match alone never inherits the winner's receipt.
    private func reconcileLifecycleIfCommitted(
        _ expected: IdentityLifecycleRecord,
        expectedRecordRevision: UInt64?,
        originalCommitRevision: StoreRevision,
        batchID: UUID,
        scope: Scope,
        generations: ContextGenerations
    ) async throws -> IdentityLifecycleCommitReceipt? {
        guard let current = try await readLifecycleRaw(
            operation: expected.operation,
            scope: scope,
            generations: generations
        ) else { return nil }
        guard current.record.transitionID == expected.transitionID else { return nil }
        let expectedSequence: UInt64?
        if let expectedRecordRevision {
            expectedSequence = Self.increment(expectedRecordRevision)
        } else {
            expectedSequence = 1
        }
        guard let expectedSequence else {
            throw IdentitiesRepositoryFailure.invalid(operation: expected.operation, scope: scope)
        }
        guard current.record == expected,
              current.recordRevision == expected.transitionSequence,
              current.record.transitionSequence == expectedSequence,
              current.record.commitBatchID == batchID,
              current.record.committedStoreRevision == originalCommitRevision.value else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: expected.operation, scope: scope)
        }
        let currentStoreRevision = try await store.revision(for: scope, generations: generations)
        guard currentStoreRevision.value >= originalCommitRevision.value else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: expected.operation, scope: scope)
        }
        return IdentityLifecycleCommitReceipt(
            record: current.record,
            recordRevision: current.recordRevision,
            originalCommitRevision: originalCommitRevision,
            currentStoreRevision: currentStoreRevision,
            disposition: .reconciled
        )
    }

    private static let zeroUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    private static func increment(_ value: UInt64) -> UInt64? {
        let (next, overflow) = value.addingReportingOverflow(1)
        return overflow ? nil : next
    }

    private static func lifecycleDraft(from record: IdentityLifecycleRecord) -> IdentityLifecycleDraft {
        IdentityLifecycleDraft(
            operation: record.operation,
            kind: record.kind,
            state: record.state,
            subjectID: record.subjectID,
            identityID: record.identityID,
            identityRevision: record.identityRevision,
            inventoryRevision: record.inventoryRevision,
            scope: record.scope,
            generations: record.generations,
            keyReference: record.keyReference,
            protectedFile: record.protectedFile,
            purpose: record.purpose,
            format: record.format,
            destination: record.destination,
            recipientID: record.recipientID,
            consentRequestID: record.consentRequestID,
            leaseID: record.leaseID,
            terminalReceiptID: record.terminalReceiptID,
            transitionID: record.transitionID,
            importBinding: record.importBinding,
            acquisitionBinding: record.acquisitionBinding
        )
    }

    private static func makeLifecycleRecord(
        _ draft: IdentityLifecycleDraft,
        sequence: UInt64,
        expectedStoreRevision: StoreRevision,
        expectedRecordRevision: UInt64?,
        batchID: UUID,
        committedStoreRevision: UInt64
    ) throws -> IdentityLifecycleRecord {
        let material = IdentityLifecycleDigestMaterial(
            formatVersion: draft.acquisitionBinding != nil ? 3 : (draft.importBinding == nil ? 1 : 2),
            operation: draft.operation,
            kind: draft.kind.rawValue,
            state: draft.state.rawValue,
            subjectID: draft.subjectID,
            identityID: draft.identityID,
            identityRevision: draft.identityRevision,
            inventoryRevision: draft.inventoryRevision,
            scope: draft.scope,
            generations: draft.generations,
            keyReference: draft.keyReference,
            protectedFile: draft.protectedFile,
            purpose: draft.purpose,
            format: draft.format,
            destination: draft.destination,
            recipientID: draft.recipientID,
            consentRequestID: draft.consentRequestID,
            leaseID: draft.leaseID,
            terminalReceiptID: draft.terminalReceiptID,
            transitionID: draft.transitionID,
            transitionSequence: sequence,
            batchID: batchID,
            expectedStoreRevision: expectedStoreRevision.value,
            expectedRecordRevision: expectedRecordRevision,
            importBinding: draft.importBinding,
            acquisitionBinding: draft.acquisitionBinding
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let digest = SHA256.hash(data: try encoder.encode(material))
            .map { String(format: "%02x", $0) }
            .joined()
        return try IdentityLifecycleRecord(
            operation: draft.operation,
            kind: draft.kind,
            state: draft.state,
            subjectID: draft.subjectID,
            identityID: draft.identityID,
            identityRevision: draft.identityRevision,
            inventoryRevision: draft.inventoryRevision,
            scope: draft.scope,
            generations: draft.generations,
            keyReference: draft.keyReference,
            protectedFile: draft.protectedFile,
            purpose: draft.purpose,
            format: draft.format,
            destination: draft.destination,
            recipientID: draft.recipientID,
            consentRequestID: draft.consentRequestID,
            leaseID: draft.leaseID,
            terminalReceiptID: draft.terminalReceiptID,
            transitionID: draft.transitionID,
            transitionSequence: sequence,
            commitBatchID: batchID,
            requestDigest: digest,
            committedStoreRevision: committedStoreRevision,
            importBinding: draft.importBinding,
            acquisitionBinding: draft.acquisitionBinding
        )
    }

    private static func permitsLifecycleTransition(
        from current: IdentityLifecycleRecord,
        to draft: IdentityLifecycleDraft
    ) -> Bool {
        if current.kind == .certificateAcquisition {
            return current.operation == draft.operation && current.scope == draft.scope
                && current.generations == draft.generations && current.keyReference == draft.keyReference
                && current.subjectID == draft.subjectID && current.transitionID != draft.transitionID
                && draft.acquisitionBinding.flatMap { proposed in current.acquisitionBinding.map(proposed.preserves) } == true
                && current.state.permitsAcquisitionTransition(to: draft.state)
        }
        // M06 must validate a negative-reconciliation receipt before requesting this transition.
        // M17 records only its identity; it does not treat an opaque receipt ID as proof.
        let negativeReconciliation = [.outcomeUnknown, .outcomePartial].contains(current.state)
            && draft.state == .refused
            && draft.terminalReceiptID != nil
            && draft.terminalReceiptID != current.terminalReceiptID
        guard current.operation == draft.operation,
              current.kind == draft.kind,
              current.subjectID == draft.subjectID,
              current.identityID == draft.identityID,
              current.identityRevision == draft.identityRevision,
              (![.portableExport, .protectedKeyCopy].contains(current.kind) || current.inventoryRevision == draft.inventoryRevision),
              current.scope == draft.scope,
              current.generations == draft.generations,
              preserved(current.keyReference, proposed: draft.keyReference),
              preserved(current.protectedFile, proposed: draft.protectedFile),
              preserved(current.importBinding, proposed: draft.importBinding),
              preserved(current.purpose, proposed: draft.purpose),
              preserved(current.format, proposed: draft.format),
              preserved(current.destination, proposed: draft.destination),
              preserved(current.recipientID, proposed: draft.recipientID),
              preserved(current.consentRequestID, proposed: draft.consentRequestID),
              preserved(current.leaseID, proposed: draft.leaseID),
              preserved(current.terminalReceiptID, proposed: draft.terminalReceiptID) || negativeReconciliation,
              current.transitionID != draft.transitionID else { return false }
        let allowed: Set<IdentityLifecycleState>
        switch current.state {
        case .admitted: allowed = [.resourceOwned, .destinationAdmitted, .refused, .cancelled, .expired]
        case .resourceOwned: allowed = [.destinationAdmitted, .consentConsumed, .outcomeUnknown,
                                        .outcomePartial, .refused, .cancelled, .expired, .revoked]
        case .destinationAdmitted: allowed = [.consentConsumed, .refused, .cancelled, .expired, .revoked]
        case .consentConsumed:
            allowed = current.kind == .pkcs12Import ? [.terminalConfirmed, .refused, .cancelled, .expired, .outcomeUnknown]
                : [.leaseBound, .cancelled, .expired, .revoked, .outcomeUnknown]
        case .leaseBound: allowed = [.leaseClaimed, .cancelled, .expired, .revoked, .outcomeUnknown]
        case .leaseClaimed: allowed = [.handoffAuthorized, .outcomeUnknown, .outcomePartial, .revoked]
        case .handoffAuthorized:
            allowed = [.portableExport, .protectedKeyCopy].contains(current.kind) && draft.terminalReceiptID != nil
                ? [.terminalConfirmed, .outcomeUnknown, .outcomePartial, .refused]
                : [.terminalConfirmed, .outcomeUnknown, .outcomePartial]
        case .outcomeUnknown: allowed = [.terminalConfirmed, .outcomePartial, .refused]
        case .outcomePartial: allowed = [.terminalConfirmed, .cleanupPending, .refused]
        case .terminalConfirmed, .refused, .cancelled, .expired, .revoked: allowed = [.cleanupPending]
        case .cleanupPending: allowed = [.cleaned]
        case .cleaned: allowed = []
        }
        return allowed.contains(draft.state)
            && (draft.state != .refused
                || ![.outcomeUnknown, .outcomePartial].contains(current.state)
                || negativeReconciliation)
    }

    private static func preserved<T: Equatable>(_ current: T?, proposed: T?) -> Bool {
        current == nil || current == proposed
    }

    private static func report(from record: OwnerStoreRecord?) -> IdentityReport? {
        switch record {
        case .identity(let report)?: report
        case .identityKeyBinding(let binding)?: binding.identity
        default: nil
        }
    }

    /// An identity's natural certificate/key binding cannot be reassigned under the same ID.
    /// A tombstone is terminal and must be written only through the dedicated tombstone path.
    /// Generic metadata updates cannot authorize a lifecycle transition or replace an existing
    /// certificate-material association. A first association is separately read and digest-bound
    /// through M06/M17 before this compare-and-swap is submitted.
    private static func permitsBindingUpdate(
        from current: IdentityReport,
        priorKeyReference: SecretRef?,
        priorCertificateMaterialReference: SecretRef?,
        to proposed: IdentityKeyBindingRecord
    ) -> Bool {
        let next = proposed.identity
        return current.lifecycleStatus != .deleted
            && next.lifecycleStatus != .deleted
            && current.lifecycleStatus == next.lifecycleStatus
            && current.identityID == next.identityID
            && current.signingKey == next.signingKey
            && current.keyOwner == next.keyOwner
            && current.scope == next.scope
            && current.generations == next.generations
            && (priorKeyReference.map { $0 == proposed.keyReference } ?? true)
            && (priorCertificateMaterialReference.map { $0 == proposed.certificateMaterialReference } ?? true)
    }

    private static func recoveryIssue(_ issue: IdentityInventoryIssue) -> RecoveryInventoryIssue {
        switch issue {
        case .partial: .partial
        case .unavailable: .unavailable
        case .stale: .stale
        case .conflicting: .conflicting
        case .accessDenied: .accessDenied
        case .corrupt: .corrupt
        case .unsupported: .unknownOwner
        }
    }

    private static func nonAuthoritativePersistedReport(
        _ report: IdentityReport,
        legacy: Bool
    ) throws -> IdentityReport {
        let lifecycle: IdentityLifecycleStatus
        if legacy || report.lifecycleStatus == .active || report.lifecycleStatus == .retainedLocalOnly {
            lifecycle = .unknown
        } else {
            lifecycle = report.lifecycleStatus
        }
        return try IdentityReport(
            identityID: report.identityID,
            signingKey: report.signingKey,
            keyOwner: report.keyOwner,
            scope: report.scope,
            generations: report.generations,
            revision: report.revision,
            lifecycleStatus: lifecycle,
            keyAvailability: .unknown,
            keyCorrespondence: .unknown,
            certificate: report.certificate,
            profileMembership: report.profileMembership,
            observedAt: report.observedAt
        )
    }
}

private final class IdentityCertificateBytesBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()

    func set(_ value: Data) {
        lock.lock()
        bytes = value
        lock.unlock()
    }

    func take() -> Data {
        lock.lock()
        defer { lock.unlock() }
        let value = bytes
        bytes = Data()
        return value
    }
}

/// Carries only an encrypted result or a redacted local computation failure across the vault's
/// synchronous callback. The lock protects the callback boundary under Swift 6 concurrency.
private final class IdentityExportComputation: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Data, Failure>?

    func succeed(_ bytes: Data) {
        lock.lock()
        defer { lock.unlock() }
        result = .success(bytes)
    }

    func fail(_ failure: Failure) {
        lock.lock()
        defer { lock.unlock() }
        result = .failure(failure)
    }

    func take() throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        defer { result = nil }
        guard let result else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure)
        }
        return try result.get()
    }
}

// MARK: - Protected portable identity export

extension IdentitiesRepository {
    private static var exportNow: MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }

    /// A policy change has its own verified account session and one-use consent. Neither an
    /// export approval nor a public binding value can enter this writer path.
    public func changeKeyExportability(_ change: IdentityExportabilityChange,
                                       interaction: InteractionPolicy) async throws -> IdentityReference {
        let identity = change.identity, operation = change.operation, scope = identity.scope
        func check() throws {
            guard !Task.isCancelled else { throw IdentitiesRepositoryFailure.cancelled(operation: operation, scope: scope) }
            guard !change.deadline.isExpired(at: Self.exportNow) else {
                throw IdentitiesRepositoryFailure.make(.deadlineExceeded, operation: operation, scope: scope)
            }
        }
        try check()
        guard interaction == .foreground, let decisionPort, let accountLease else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }
        _ = try await inspect(identity)
        guard let raw = try await readRaw(identityID: identity.identityID, scope: scope, generations: identity.generations),
              case .identityKeyBinding(let binding) = raw.record,
              binding.identity.revision == identity.identityRevision,
              binding.identity.lifecycleStatus != .deleted, binding.exportability != change.state else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }
        switch binding.identity.keyOwner {
        case .account(let accountID) where accountID == change.ownerScope.accountID:
            break
        case .team(let team) where team.accountID == change.ownerScope.accountID && team.appleTeamID == change.ownerScope.teamID:
            break
        default:
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }
        let revision = try await store.revision(for: scope, generations: identity.generations)
        guard Self.increment(revision.value) == identity.inventoryRevision.rawValue else {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: scope)
        }
        let ownerSession = try await accountLease(change.ownerScope, .signingIdentity)
        try check()
        try ownerSession.validate(scope: change.ownerScope, purpose: .signingIdentity, at: Self.exportNow)
        let decision = try DecisionRequest(id: DecisionID(UUID()), operationID: operation.operationID,
            attemptID: operation.attemptID, generations: change.ownerScope.generations, deadline: change.deadline,
            choices: [.approve, .reject])
        let prompt = try IdentityExportabilityConsentPrompt(request: decision, change: change,
            keyReference: binding.keyReference, priorPolicyRevision: binding.exportPolicy?.revision ?? 0)
        let answer = try await decisionPort.request(prompt, interaction: interaction)
        try check()
        let choice: DecisionChoice
        do {
            choice = try decision.validate(answer, in: DecisionValidationContext(operationID: operation.operationID,
                attemptID: operation.attemptID, generations: change.ownerScope.generations), at: Self.exportNow)
        } catch { throw IdentitiesRepositoryFailure.stale(operation: operation, scope: scope) }
        guard choice == .approve else { throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope) }

        // The current vault representation is an exact software PKCS#8 value. A hardware
        // handle, non-extractable item, absent item or mismatched key cannot be granted export.
        if change.state == .exportable {
            let material = try await readCertificateMaterial(IdentityCertificateMaterialRequest(
                identity: identity, operation: operation, deadline: change.deadline))
            if let refusal = try await inspectTransferableKey(binding, certificate: material.leafDER,
                identity: identity, operation: operation, deadline: change.deadline) {
                throw refusal
            }
        }
        try check()
        // Reacquire M03's live owner session after suspension. A changed session cannot reuse consent.
        let currentSession = try await accountLease(change.ownerScope, .signingIdentity)
        try check()
        try currentSession.validate(scope: change.ownerScope, purpose: .signingIdentity, at: Self.exportNow)
        guard currentSession.reference == ownerSession.reference,
              currentSession.credentialReference == ownerSession.credentialReference else {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: scope)
        }
        try await requireCurrentStoreRevision(revision, scope: scope, generations: identity.generations, operation: operation)
        guard let current = try await readRaw(identityID: identity.identityID, scope: scope, generations: identity.generations),
              current.record == .identityKeyBinding(binding) else {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: scope)
        }
        try check()
        let (nextIdentity, identityOverflow) = binding.identity.revision.rawValue.addingReportingOverflow(1)
        let (nextPolicy, policyOverflow) = (binding.exportPolicy?.revision ?? 0).addingReportingOverflow(1)
        guard !identityOverflow, !policyOverflow, let nextStore = Self.increment(revision.value),
              let nextInventory = Self.increment(nextStore) else {
            throw IdentitiesRepositoryFailure.invalid(operation: operation, scope: scope)
        }
        let updatedReport = try binding.identity.revised(to: IdentityRevision(rawValue: nextIdentity))
        let policy = try IdentityKeyExportPolicy(state: change.state, revision: nextPolicy,
            identity: updatedReport, keyReference: binding.keyReference)
        let updated = try IdentityKeyBindingRecord(identity: updatedReport, keyReference: binding.keyReference,
            certificateMaterialReference: binding.certificateMaterialReference, exportPolicy: policy)
        let result = try IdentityReference(identityID: identity.identityID, scope: scope, generations: identity.generations,
            inventoryRevision: IdentityInventoryRevision(rawValue: nextInventory), identityRevision: updatedReport.revision)
        // The operation ID is also the durable batch identity, so an unknown result retains
        // a stable correlation for explicit reconciliation without redispatching the mutation.
        let plan = try OwnerMutationPlan(id: operation.operationID.rawValue, owner: .identities, operation: operation, scope: scope,
            generations: identity.generations, deadline: change.deadline, mutations: [.upsert(.identityKeyBinding(updated))])
        let receipt = try await store.commitIdentityExportPolicyMutation(plan, expectedRevision: revision)
        if case .unknown(let failure) = receipt.disposition { throw failure }
        return result
    }

    /// The destination is only a proposal. M06 admits it against the current identity and
    /// the existing M17 adapter's exact supported endpoint. No default endpoint is trusted.
    public func admitProtectedDestination(
        _ request: IdentityProtectedDestinationRequest
    ) async throws -> IdentityProtectedDestinationAdmission {
        let identity = request.identity, operation = request.operation
        try request.validate(at: Self.exportNow)
        guard let files = exportFiles, exportInput != nil,
              certificateVault != nil, decisionPort != nil,
              schema.version >= PrivateStore.identityLifecycleWriterSchemaVersion else {
            throw IdentitiesRepositoryFailure.unavailable(scope: identity.scope)
        }
        let recipient = try await files.identityRecipientBinding(for: request)
        _ = try await inspect(identity)
        guard let current = try await readRaw(identityID: identity.identityID, scope: identity.scope,
                                             generations: identity.generations),
              case .identityKeyBinding(let binding) = current.record,
              binding.exportability == .exportable,
              binding.identity.identityID == identity.identityID,
              binding.identity.revision == identity.identityRevision,
              binding.identity.scope == identity.scope, binding.identity.generations == identity.generations,
              binding.identity.lifecycleStatus == .active || binding.identity.lifecycleStatus == .retainedLocalOnly,
              binding.identity.keyAvailability == .available, binding.identity.keyCorrespondence == .verified,
              binding.certificateMaterialReference != nil else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: identity.scope)
        }
        try binding.keyReference.validate(owner: .identities, purpose: .signingKey, scope: identity.scope,
            generations: identity.generations, protectionClass: .signingKey)
        guard try await readLifecycleRaw(operation: operation, scope: identity.scope,
                                         generations: identity.generations) == nil else {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: identity.scope)
        }
        let revision = try await store.revision(for: identity.scope, generations: identity.generations)
        guard Self.increment(revision.value) == identity.inventoryRevision.rawValue else {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: identity.scope)
        }
        try request.validate(at: Self.exportNow)
        guard try await files.identityRecipientBinding(for: request) == recipient else {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: identity.scope)
        }
        pendingExports = pendingExports.filter { !$0.value.admission.request.deadline.isExpired(at: Self.exportNow) }
        guard pendingExports.count < 512,
              !pendingExports.values.contains(where: { $0.admission.request.operation == operation }) else {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: identity.scope)
        }
        let admission = IdentityProtectedDestinationAdmission(id: UUID(), request: request)
        pendingExports[admission.id] = PendingIdentityExport(admission: admission, recipient: recipient,
            binding: binding, revision: revision, state: .admitted)
        return admission
    }

    /// The exact pending decision is retained by M06. Caller-created approval values and the
    /// generic explicitConsent flag cannot authorize a transfer.
    public func authorizeProtectedTransfer(
        _ admission: IdentityProtectedDestinationAdmission,
        protection: ExportProtection, interaction: InteractionPolicy
    ) async throws -> IdentityProtectedTransferRequest {
        let request = admission.request, identity = request.identity, operation = request.operation
        try request.validate(at: Self.exportNow)
        guard interaction == .foreground, let decisionPort,
              var pending = pendingExports[admission.id], pending.admission == admission,
              case .admitted = pending.state,
              protection.requiresPassphrase, protection.passphrase != nil else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: identity.scope)
        }
        try protection.validate(operation: operation, scope: identity.scope, generations: identity.generations,
                                at: Self.exportNow)
        let decision = try DecisionRequest(id: DecisionID(UUID()), operationID: operation.operationID,
            attemptID: operation.attemptID, generations: identity.generations, deadline: request.deadline,
            choices: [.approve, .reject])
        pending.state = .awaitingDecision
        pendingExports[admission.id] = pending
        do {
            try await validateLiveExport(pending, revision: pending.revision)
            let answer: DecisionAnswer
            switch request.purpose {
            case .portableExport:
                let prompt = try IdentityExportConsentPrompt(request: decision, admission: admission, protection: protection)
                answer = try await decisionPort.request(prompt, interaction: interaction)
            case .protectedKeyCopy:
                guard let policy = pending.binding.exportPolicy else {
                    throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: identity.scope)
                }
                let prompt = try IdentityKeyCopyConsentPrompt(request: decision, admission: admission,
                    protection: protection, keyPolicy: policy)
                answer = try await decisionPort.request(prompt, interaction: interaction)
            }
            try request.validate(at: Self.exportNow)
            let choice: DecisionChoice
            do {
                choice = try decision.validate(answer, in: DecisionValidationContext(operationID: operation.operationID,
                    attemptID: operation.attemptID, generations: identity.generations), at: Self.exportNow)
            } catch {
                throw IdentitiesRepositoryFailure.stale(operation: operation, scope: identity.scope)
            }
            guard choice == .approve else {
                throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: identity.scope)
            }
            let approved = try IdentityProtectedTransferRequest(
                approval: IdentityProtectedTransferApproval(admission: admission, decisionRequest: decision, answer: answer),
                protection: protection)
            try approved.validate(at: Self.exportNow)
            try await validateLiveExport(pending, revision: pending.revision)
            guard var live = pendingExports[admission.id], live.admission == admission,
                  case .awaitingDecision = live.state else {
                throw IdentitiesRepositoryFailure.stale(operation: operation, scope: identity.scope)
            }
            live.state = .approved(approved)
            pendingExports[admission.id] = live
            return approved
        } catch {
            if var live = pendingExports[admission.id] {
                live.state = .consumed
                pendingExports[admission.id] = live
            }
            throw error
        }
    }

    private func validateLiveExport(_ pending: PendingIdentityExport, revision: StoreRevision) async throws {
        let request = pending.admission.request, identity = request.identity, operation = request.operation
        try request.validate(at: Self.exportNow)
        guard let files = exportFiles, try await files.identityRecipientBinding(for: request) == pending.recipient else {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: identity.scope)
        }
        let actualRevision = try await store.revision(for: identity.scope, generations: identity.generations)
        guard actualRevision == revision,
              let raw = try await readRaw(identityID: identity.identityID, scope: identity.scope,
                                          generations: identity.generations),
              pending.binding.exportability == .exportable,
              raw.record == .identityKeyBinding(pending.binding) else {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: identity.scope)
        }
        try request.validate(at: Self.exportNow)
        guard try await files.identityRecipientBinding(for: request) == pending.recipient else {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: identity.scope)
        }
    }

    /// Reborrow the exact protected reference at the final copy boundary. Validation during
    /// serialization cannot establish that the current key is still intrinsically exportable.
    private func revalidateCopyKey(_ pending: PendingIdentityExport, certificate: Data) async throws {
        let request = pending.admission.request
        try request.validate(at: Self.exportNow)
        if let refusal = try await inspectTransferableKey(pending.binding, certificate: certificate,
            identity: request.identity, operation: request.operation, deadline: request.deadline) {
            throw refusal
        }
    }

    /// Returns only a refusal from the software-key check. Vault admission errors stay errors.
    private func inspectTransferableKey(_ binding: IdentityKeyBindingRecord, certificate: Data,
                                       identity: IdentityReference, operation: OperationIdentity,
                                       deadline: MonotonicDeadline) async throws -> Failure? {
        let scope = identity.scope
        let request = IdentityCertificateMaterialRequest(identity: identity, operation: operation, deadline: deadline)
        try request.validate(at: Self.exportNow)
        guard let vault = certificateVault else { throw IdentitiesRepositoryFailure.unavailable(scope: scope) }
        let authorization = try VaultScope(owner: .identities, operation: operation, scope: scope,
            generations: identity.generations, allowedActions: [.borrow, .release], allowedPurposes: [.signingKey],
            deadline: deadline)
        let computation = IdentityExportComputation()
        try await vault.withOwnerBoundSigningKey(binding, authorization: authorization) { bytes in
            do {
                try ProtectedPKCS12Codec.validateExportableKey(bytes, certificate: certificate,
                    deadline: deadline, operation: operation, scope: scope)
                computation.succeed(Data())
            } catch {
                computation.fail((error as? Failure) ?? IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope))
            }
        }
        do {
            _ = try computation.take()
        } catch let failure as Failure where failure.code == .userRejected {
            return failure
        }
        try request.validate(at: Self.exportNow)
        return nil
    }

    private static func exportDraft(
        _ pending: PendingIdentityExport, state: IdentityLifecycleState,
        file: ProtectedFileReference? = nil, consent: UUID? = nil, lease: UUID? = nil,
        terminal: UUID? = nil, transition: UUID = UUID()
    ) -> IdentityLifecycleDraft {
        let request = pending.admission.request, identity = request.identity
        let kind: IdentityLifecycleKind = request.purpose == .portableExport ? .portableExport : .protectedKeyCopy
        return IdentityLifecycleDraft(operation: request.operation, kind: kind, state: state,
            subjectID: identity.identityID.rawValue, identityID: identity.identityID,
            identityRevision: identity.identityRevision.rawValue, inventoryRevision: identity.inventoryRevision.rawValue,
            scope: identity.scope, generations: identity.generations, keyReference: pending.binding.keyReference,
            protectedFile: file, purpose: kind.rawValue,
            format: ExportProtection.Format.pkcs12Identity.rawValue, destination: request.destination.rawValue,
            recipientID: request.recipientID, consentRequestID: consent, leaseID: lease,
            terminalReceiptID: terminal, transitionID: transition)
    }

    private func advanceExport(
        _ pending: PendingIdentityExport, state: IdentityLifecycleState, prior: IdentityLifecycleCommitReceipt?,
        file: ProtectedFileReference? = nil, consent: UUID? = nil, lease: UUID? = nil, terminal: UUID? = nil,
        deadline: MonotonicDeadline
    ) async throws -> IdentityLifecycleCommitReceipt {
        let draft = Self.exportDraft(pending, state: state, file: file, consent: consent, lease: lease, terminal: terminal)
        return try await persistLifecycleTransition(draft, batchID: draft.transitionID,
            expectedStoreRevision: prior?.currentStoreRevision ?? pending.revision,
            expectedRecordRevision: prior?.recordRevision, deadline: deadline)
    }

    public func transferProtectedIdentity(
        _ request: IdentityProtectedTransferRequest
    ) async throws -> IdentityProtectedHandoffReceipt {
        let identity = request.identity, operation = request.operation, scope = identity.scope
        try request.validate(at: Self.exportNow)
        let admission = request.destinationAdmission
        guard let pending = pendingExports[admission.id], pending.admission == admission,
              case .approved(let approved) = pending.state, approved == request,
              request.protection.requiresPassphrase,
              let files = exportFiles, let vault = certificateVault, let input = exportInput,
              let passphrase = request.protection.passphrase else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }
        // Consume before the first suspension. A copied request cannot run a second transfer.
        var consumedPending = pending
        consumedPending.state = .consumed
        pendingExports[admission.id] = consumedPending
        try await validateLiveExport(pending, revision: pending.revision)

        // Read certificate material while the original inventory revision is still current.
        // M06 rechecks the exact stored binding after each subsequent suspension.
        let material = try await readCertificateMaterial(IdentityCertificateMaterialRequest(
            identity: identity, operation: operation, deadline: admission.request.deadline))
        try await validateLiveExport(pending, revision: pending.revision)
        guard material.certificateID == pending.binding.identity.signingKey.certificateID else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
        }

        let deadline = admission.request.deadline, generations = identity.generations
        let consent = request.approval.decisionRequest.id.rawValue
        let admitted = try await advanceExport(pending, state: .admitted, prior: nil, deadline: deadline)
        try await validateLiveExport(pending, revision: admitted.currentStoreRevision)
        let destination = try await advanceExport(pending, state: .destinationAdmitted, prior: admitted, deadline: deadline)
        try await validateLiveExport(pending, revision: destination.currentStoreRevision)
        let consumed = try await advanceExport(pending, state: .consentConsumed, prior: destination,
                                               consent: consent, deadline: deadline)
        try await validateLiveExport(pending, revision: consumed.currentStoreRevision)

        let vaultScope = try VaultScope(owner: .identities, operation: operation, scope: scope,
            generations: generations, allowedActions: [.borrow, .release, .export],
            allowedPurposes: [.signingKey, request.purpose.protectionPurpose], deadline: deadline)
        // Input access uses the existing one-shot input acquisition contract. No password is
        // stored in the vault or included in the exported lease.
        let inputScope = try VaultScope(owner: .identities, operation: operation, scope: scope,
            generations: generations, allowedActions: [.store], allowedPurposes: [.exportPassphrase], deadline: deadline)
        let computation = IdentityExportComputation()
        let codec = ProtectedPKCS12Codec(inputAccess: input, vault: vault)
        let chain = [material.issuerDER].compactMap { $0 } + material.chainDER
        try await vault.withOwnerBoundSigningKey(pending.binding, authorization: vaultScope) { bytes in
                // The vault treats a throwing borrower as an uncertain effect. This borrower
                // performs only bounded local computation, so preserve its typed failure here.
                do {
                    try request.validate(at: Self.exportNow)
                    guard !bytes.isEmpty, bytes.count <= 64 * 1024, let base = bytes.baseAddress else {
                        throw IdentitiesRepositoryFailure.invalid(operation: operation, scope: scope)
                    }
                    var key = Data(bytes: base, count: bytes.count)
                    defer { key.resetBytes(in: 0..<key.count) }
                    try input.withSecretInput(passphrase, authorization: inputScope, at: Self.exportNow) { raw, binding in
                        guard binding.issuer == .appPresentation, !raw.isEmpty, raw.count <= 256,
                              let address = raw.baseAddress else {
                            throw IdentitiesRepositoryFailure.invalid(operation: operation, scope: scope)
                        }
                        var password = Data(bytes: address, count: raw.count)
                        defer { password.resetBytes(in: 0..<password.count) }
                        let output = try codec.encodeEncryptedContainer(privateKeyDER: key, leafCertificateDER: material.leafDER,
                            chainDER: chain, password: password, deadline: deadline, operation: operation, scope: scope)
                        computation.succeed(output)
                    }
                } catch {
                    computation.fail((error as? Failure) ?? IdentitiesRepositoryFailure.make(
                        error is CancellationError ? .cancelled : .invalidInput, operation: operation, scope: scope))
                }
        }
#if DEBUG
        if let exportTestBarrier { await exportTestBarrier(.serialized) }
#endif
        try await validateLiveExport(pending, revision: consumed.currentStoreRevision)
        var output = try computation.take()
        defer { if !output.isEmpty { output.resetBytes(in: 0..<output.count) } }
        guard !output.isEmpty, output.count <= ProtectedIdentityInput.maximumInputBytes else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        let now = Self.exportNow
        let leaseCap = try now.advanced(byNanoseconds: ProtectedFileStore.maximumLeaseDurationNanoseconds)
        let leaseDeadline = MonotonicDeadline(instant: min(deadline.instant, leaseCap))
        let file = try ProtectedFileReference(id: UUID(), rootID: pending.recipient.rootID, owner: .identities,
            operation: operation, scope: scope, generations: generations,
            digest: SHA256Digest(bytes: Data(SHA256.hash(data: output))), byteCount: UInt64(output.count), revision: 1)
        let lease = try ExportLease(id: UUID(), stagedOutputID: file.id, rootID: file.rootID,
            handoffID: admission.id, owner: .identities, protection: request.protection, operation: operation,
            scope: scope, generations: generations, deadline: leaseDeadline, issuedAt: now)
        let fileScope = try FileScope(rootID: file.rootID, owner: .identities, operation: operation,
            scope: scope, generations: generations, allowedActions: [.write, .read, .delete], deadline: deadline)

        // The exact prospective output is held durably before any protected-file write.
        let bound = try await advanceExport(pending, state: .leaseBound, prior: consumed,
            file: file, consent: consent, lease: lease.id, deadline: deadline)
#if DEBUG
        if let exportTestBarrier { await exportTestBarrier(.leaseBound) }
#endif
        try await validateLiveExport(pending, revision: bound.currentStoreRevision)
        let stage = try ProtectedFileStage(id: file.id, source: .identityExport, operation: operation,
            scope: scope, generations: generations, digest: file.digest, byteCount: file.byteCount, deadline: leaseDeadline)
        let staged = try await files.stageIdentityExport(stage, bytes: output, authorization: fileScope)
        guard case .staged(let actual) = staged.outcome, actual == file else {
            throw Self.exportUncertain(operation: operation, scope: scope, partial: false)
        }
        try await validateLiveExport(pending, revision: bound.currentStoreRevision)
        let claimed = try await vault.vault(.export(lease), authorization: vaultScope)
        guard case .exported(let actualLease) = claimed.outcome, actualLease == lease else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }
        let claimedState = try await advanceExport(pending, state: .leaseClaimed, prior: bound,
            file: file, consent: consent, lease: lease.id, deadline: deadline)
        try await validateLiveExport(pending, revision: claimedState.currentStoreRevision)
        let authorized = try await advanceExport(pending, state: .handoffAuthorized, prior: claimedState,
            file: file, consent: consent, lease: lease.id, deadline: deadline)

        // From here a lost response may follow an irreversible effect. Record the observed
        // result outside caller cancellation, without retrying the recipient or issuing a lease.
        let delivery: ProtectedIdentityDelivery
        do {
#if DEBUG
            if let exportTestBarrier { await exportTestBarrier(.handoffAuthorized) }
#endif
            try await validateLiveExport(pending, revision: authorized.currentStoreRevision)
            if request.purpose == .protectedKeyCopy {
                try await revalidateCopyKey(pending, certificate: material.leafDER)
                try await validateLiveExport(pending, revision: authorized.currentStoreRevision)
            }
            try request.validate(at: Self.exportNow)
            try lease.validate(owner: .identities, protection: request.protection, handoffID: admission.id,
                operation: operation, scope: scope, generations: generations, at: Self.exportNow)
            let handoff: @Sendable () async throws -> ProtectedIdentityDelivery = { [store] in
                try await store.handoffIdentityExport(binding: pending.binding, lifecycle: authorized.record,
                    expectedRevision: authorized.currentStoreRevision, request: request, lease: lease,
                    recipient: pending.recipient, files: files, authorization: fileScope)
            }
            if let handoffAuthority {
                let selected = handoffAuthority.scope
                guard selected.scope == scope, selected.generations.account == generations.account,
                      selected.generations.team == generations.team else {
                    throw IdentitiesRepositoryFailure.stale(operation: operation, scope: scope)
                }
                let signing = try await handoffAuthority.accounts.lease(selected, purpose: .signingIdentity)
                delivery = try await handoffAuthority.accounts.withCurrentSigningAuthority(signing, handoff)
            } else {
                delivery = try await handoff()
            }
        } catch {
            delivery = .unknown(Self.exportUncertain(operation: operation, scope: scope, partial: false))
        }
        let terminalID = UUID()
        let terminalState: IdentityLifecycleState
        switch delivery {
        case .confirmed: terminalState = .terminalConfirmed
        case .partial: terminalState = .outcomePartial
        case .rejected(let failure):
            switch failure.effectCertainty {
            case .unavailable, .cancelled: terminalState = .refused
            case .partial: terminalState = .outcomePartial
            case .unknown, .confirmed: terminalState = .outcomeUnknown
            }
        case .unknown: terminalState = .outcomeUnknown
        }
        let recorded = await Task.detached { [self] () -> IdentityLifecycleCommitReceipt? in
            do {
                let fresh = try await store.revision(for: scope, generations: generations)
                let cleanupNow = Self.exportNow
                let evidenceDeadline = MonotonicDeadline(instant: try cleanupNow.advanced(byNanoseconds: Self.certificateMaterialLeaseCleanupNanoseconds))
                let prior = IdentityLifecycleCommitReceipt(record: authorized.record, recordRevision: authorized.recordRevision,
                    originalCommitRevision: authorized.originalCommitRevision, currentStoreRevision: fresh, disposition: .reconciled)
                return try await advanceExport(pending, state: terminalState, prior: prior, file: file, consent: consent,
                    lease: lease.id, terminal: terminalID, deadline: evidenceDeadline)
            } catch { return nil }
        }.value
        guard let recorded else {
            throw Self.exportUncertain(operation: operation, scope: scope, partial: terminalState == .outcomePartial)
        }
        guard terminalState == .terminalConfirmed || terminalState == .refused else {
            throw Self.exportUncertain(operation: operation, scope: scope, partial: terminalState == .outcomePartial)
        }

        // Cleanup is separately recorded and never changes the confirmed handoff result.
        await Task.detached { [self] in
            do {
                let cleanupNow = Self.exportNow
                let cleanupDeadline = MonotonicDeadline(instant: try cleanupNow.advanced(byNanoseconds: Self.certificateMaterialLeaseCleanupNanoseconds))
                let fresh = try await store.revision(for: scope, generations: generations)
                let prior = IdentityLifecycleCommitReceipt(record: recorded.record, recordRevision: recorded.recordRevision,
                    originalCommitRevision: recorded.originalCommitRevision, currentStoreRevision: fresh, disposition: .reconciled)
                let cleaning = try await advanceExport(pending, state: .cleanupPending, prior: prior,
                    file: file, consent: consent, lease: lease.id, terminal: terminalID, deadline: cleanupDeadline)
                let cleanupScope = try FileScope(rootID: file.rootID, owner: .identities, operation: operation,
                    scope: scope, generations: generations, allowedActions: [.delete], deadline: cleanupDeadline)
                let result = try await files.files(.cleanupStage(file, expectedRevision: file.revision), authorization: cleanupScope)
                guard case .cleaned(let removed) = result.outcome, removed == file else { return }
                _ = try await advanceExport(pending, state: .cleaned, prior: cleaning, file: file, consent: consent,
                    lease: lease.id, terminal: terminalID, deadline: cleanupDeadline)
            } catch {
                // A failed cleanup leaves its durable protective lifecycle record intact.
            }
        }.value
        if case .rejected(let failure) = delivery, terminalState == .refused { throw failure }
        return IdentityProtectedHandoffReceipt(id: terminalID, request: request, exportLeaseID: lease.id, completedAt: Self.exportNow)
    }

    private static func exportUncertain(operation: OperationIdentity, scope: Scope, partial: Bool) -> Failure {
        Failure(classification: FailureClassification(domain: .security, code: partial ? .partialEffect : .unknownOutcome,
            phase: .committing, retry: .afterReconciliation, effectCertainty: partial ? .partial : .unknown,
            recoveryAction: .reconcileEffect), operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }
}

// MARK: - Certificate revocation

extension IdentitiesRepository {
    public func revokeCertificate(_ request: IdentityCertificateRevocationRequest,
                                  interaction: InteractionPolicy) async throws -> IdentityCertificateRevocationResult {
        let operation = request.operation
        let scope = request.identity.scope
        guard schema.version >= PrivateStore.certificateRevocationWriterSchemaVersion,
              let services = certificateRevocation, let accountLease, let decisionPort else {
            throw IdentitiesRepositoryFailure.unavailable(scope: scope)
        }
        try checkRevocation(request.intent.deadline, request: request, clock: services.clock)
        guard interaction == .foreground, activeCertificateRevocations.insert(operation.operationID).inserted else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }
        defer { activeCertificateRevocations.remove(operation.operationID) }
        let journal = PortalCertificateJournalAdmission(store: store, schema: schema, authority: services.authority)
        if try await journal.read(request) != nil {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }

        let (prepared, material, signing, portal, leaf) = try await prepareCertificateRevocation(request,
            services: services, accountLease: accountLease)
        let decision = try DecisionRequest(id: DecisionID(UUID()), operationID: operation.operationID,
            attemptID: operation.attemptID, generations: request.owner.generations, deadline: request.intent.deadline,
            choices: [.approve, .reject])
        let prompt = try IdentityCertificateRevocationPrompt(request: decision, selection: request, observation: prepared.0)
        let answer = try await decisionPort.request(prompt, interaction: interaction)
        try checkRevocation(request.intent.deadline, request: request, clock: services.clock)
        let choice: DecisionChoice
        do {
            choice = try decision.validate(answer, in: DecisionValidationContext(operationID: operation.operationID,
                attemptID: operation.attemptID, generations: request.owner.generations), at: services.clock.now())
        } catch { throw IdentitiesRepositoryFailure.stale(operation: operation, scope: scope) }
        guard choice == .approve else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }

        let consent = IdentityCertificateRevocationConsent(decision: decision.id, observation: prepared.0,
            signingSession: signing, portalSession: portal, identityEffect: request.intent, portalEffect: prepared.1,
            leaf: leaf, configurationScope: request.configurationScope)
        let authorization = PortalCertificateAuthorization(consentID: decision.id.rawValue, original: prepared.0,
            signingSession: signing, portalSession: portal, identityEffect: request.intent, portalEffect: prepared.1,
            configurationScope: request.configurationScope, ownerLeafReference: leaf, ownerConsent: consent)
        let record: PortalCertificateJournalRecord
        do {
            record = try await services.portal.revokeCertificate(authorization, material: material, journal: journal)
        } catch let pending as PortalCertificateOutcomePending {
            pendingCertificateReplies[operation.operationID] = pending
            record = try await restoreCertificateReply(request, journal: journal)
        } catch {
            // A failed call after writer admission may have left an exact protected row.
            if let current = try? await journal.read(request) { return try revocationResult(current, request: request) }
            throw error
        }
        let resolution = IdentityCertificateRevocationResolution(owner: request.owner,
            configurationRevision: request.configurationRevision, deadline: request.intent.deadline)
        return try await completeCertificateOwnerRevocation(record, request: request, resolution: resolution,
                                                           signing: signing, journal: journal, clock: services.clock)
    }

    private func prepareCertificateRevocation(_ request: IdentityCertificateRevocationRequest,
        services: IdentityCertificateRevocationServices, accountLease: AccountLease) async throws
    -> ((PortalCertificateObservation, EffectIntent), IdentityCertificateMaterialRead, SessionLease, SessionLease, SecretRef) {
        let operation = request.operation
        let scope = request.identity.scope
        try checkRevocation(request.intent.deadline, request: request, clock: services.clock)
        let (binding, inventory) = try await revocationBinding(request)
        guard inventory == request.identity.inventoryRevision.rawValue else {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: scope)
        }
        guard binding.identity.lifecycleStatus.admitsNewCertificateRevocation,
              let leaf = binding.certificateMaterialReference,
              let priorDigest = request.intent.priorDigest, let desiredDigest = request.intent.desiredDigest else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: operation, scope: scope)
        }
        let intent = try IdentityEffectPrecondition(operation: operation, effectID: request.intent.effectID,
            identityID: request.identity.identityID, signingKey: binding.identity.signingKey, scope: request.owner,
            revision: request.identity.identityRevision, priorStateDigest: priorDigest, desiredStateDigest: desiredDigest,
            deadline: request.intent.deadline)
        let signing = try await accountLease(request.owner, .signingIdentity)
        try intent.validate(session: signing, effect: request.intent, at: services.clock.now())
        let portal = try await accountLease(request.owner, .portalMutation)
        try checkRevocation(request.intent.deadline, request: request, clock: services.clock)
        try portal.validate(scope: request.owner, purpose: .portalMutation, at: services.clock.now())
        let material = try await readCertificateMaterial(IdentityCertificateMaterialRequest(
            identity: request.identity, operation: operation, deadline: request.intent.deadline))
        try checkRevocation(request.intent.deadline, request: request, clock: services.clock)
        let prepared = try await services.portal.prepareCertificateRevocation(request, intent: intent,
            material: material, signingSession: signing, portalSession: portal)
        try checkRevocation(request.intent.deadline, request: request, clock: services.clock)
        return (prepared, material, signing, portal, leaf)
    }

    public func reconcileCertificateRevocation(_ request: IdentityCertificateRevocationRequest,
                                               resolution: IdentityCertificateRevocationResolution) async throws
    -> IdentityCertificateRevocationResult {
        let scope = request.identity.scope
        guard let services = certificateRevocation, let accountLease, resolution.owner.scope == scope else {
            throw IdentitiesRepositoryFailure.unavailable(scope: scope)
        }
        guard !activeCertificateRevocations.contains(request.operation.operationID) else {
            throw IdentitiesRepositoryFailure.make(.userRejected, operation: request.operation, scope: scope)
        }
        try checkRevocation(resolution.deadline, request: request, clock: services.clock)
        let signing = try await accountLease(resolution.owner, .signingIdentity)
        try checkRevocation(resolution.deadline, request: request, clock: services.clock)
        try signing.validate(scope: resolution.owner, purpose: .signingIdentity, at: services.clock.now())
        let journal = PortalCertificateJournalAdmission(store: store, schema: schema, authority: services.authority)

        let record = try await services.authority.withCurrentSigningAuthority(signing) {
            guard let stored = try await journal.read(request) else { return nil as PortalCertificateJournalRecord? }
            if stored.claim == nil, stored.outcome == nil, stored.ownerLeafReference != nil {
                // A restart or stopped caller can settle just the exact unclaimed reservation.
                // The M17 CAS decides whether another caller has already won the claim.
                return try await journal.closeUnclaimed(stored)
            }
            return stored
        }
        guard let record else { throw IdentitiesRepositoryFailure.unavailable(scope: scope) }
        let current = pendingCertificateReplies[request.operation.operationID] == nil
            ? record : try await restoreCertificateReply(request, journal: journal)
        return try await completeCertificateOwnerRevocation(current, request: request, resolution: resolution,
                                                           signing: signing, journal: journal, clock: services.clock)
    }

    private func restoreCertificateReply(_ request: IdentityCertificateRevocationRequest,
                                         journal: PortalCertificateJournalAdmission) async throws
    -> PortalCertificateJournalRecord {
        if let pending = pendingCertificateReplies[request.operation.operationID],
           pending.evidence.exactIdentity.matches(request) {
            if let restored = try? await journal.reconcile(pending) {
                pendingCertificateReplies.removeValue(forKey: request.operation.operationID)
                return restored
            }
            if let existing = try? await journal.read(request), let outcome = existing.outcome {
                guard existing.claim == pending.evidence.exactClaim, outcome == pending.evidence.verifiedOutcome else {
                    throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: request.operation, scope: request.identity.scope)
                }
                pendingCertificateReplies.removeValue(forKey: request.operation.operationID)
                return existing
            }
            // While still in this process, preserve the stronger verified acknowledgement
            // and its exact save token. The journal's claim stays protective across restart.
            throw IdentitiesRepositoryFailure.make(.unknownOutcome, operation: request.operation, scope: request.identity.scope)
        }
        guard let known = try await journal.read(request) else {
            throw IdentitiesRepositoryFailure.unavailable(scope: request.identity.scope)
        }
        return known
    }

    private func completeCertificateOwnerRevocation(_ record: PortalCertificateJournalRecord,
                                                    request: IdentityCertificateRevocationRequest,
                                                    resolution: IdentityCertificateRevocationResolution,
                                                    signing: SessionLease, journal: PortalCertificateJournalAdmission,
                                                    clock: any MonotonicClock) async throws
    -> IdentityCertificateRevocationResult {
        let known = try revocationResult(record, request: request)
        guard known.state == .confirmedSuccessPendingOwner else { return known }
        do {
            try checkRevocation(resolution.deadline, request: request, clock: clock)
            let (binding, inventory) = try await revocationBinding(request)
            let revoked = try PortalCertificateOwnerTransition.bindingAfterRevocation(binding)
            let transition = PortalCertificateOwnerTransition(record: record, prior: binding, revoked: revoked,
                session: signing, resolution: resolution, expectedInventoryRevision: inventory)
            return try revocationResult(await journal.settle(transition), request: request)
        } catch {
            // A past confirmed remote fact survives cancellation, changed live authority,
            // and failed or uncertain owner writes. Only exact M17 readback releases it.
            return known
        }
    }

    private func revocationBinding(_ request: IdentityCertificateRevocationRequest) async throws
    -> (IdentityKeyBindingRecord, UInt64) {
        let reference = request.identity
        guard let raw = try await readRaw(identityID: reference.identityID, scope: reference.scope,
                                          generations: reference.generations),
              case .identityKeyBinding(let binding)? = raw.record,
              binding.identity.revision == reference.identityRevision,
              binding.identity.certificate.certificateID == request.certificateID,
              binding.identity.signingKey.accountTeam == request.resource.accountTeam else {
            throw IdentitiesRepositoryFailure.stale(operation: request.operation, scope: reference.scope)
        }
        let revision = try await store.revision(for: reference.scope, generations: reference.generations)
        let (inventory, overflow) = revision.value.addingReportingOverflow(1)
        guard !overflow else { throw IdentitiesRepositoryFailure.invalid(operation: request.operation, scope: reference.scope) }
        return (binding, inventory)
    }

    private func checkRevocation(_ deadline: MonotonicDeadline, request: IdentityCertificateRevocationRequest,
                                  clock: any MonotonicClock) throws {
        if Task.isCancelled {
            throw IdentitiesRepositoryFailure.cancelled(operation: request.operation, scope: request.identity.scope)
        }
        guard !deadline.isExpired(at: clock.now()) else {
            throw IdentitiesRepositoryFailure.make(.deadlineExceeded, operation: request.operation, scope: request.identity.scope)
        }
    }

    private func revocationResult(_ record: PortalCertificateJournalRecord, request: IdentityCertificateRevocationRequest)
    throws -> IdentityCertificateRevocationResult {
        guard record.identity.matches(request) else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: request.operation, scope: request.identity.scope)
        }
        let state: IdentityCertificateRevocationResult.State
        let reference: IdentityReference
        if let settlement = record.ownerSettlement {
            state = .revoked
            reference = try IdentityReference(identityID: request.identity.identityID, scope: request.identity.scope,
                generations: request.identity.generations,
                inventoryRevision: IdentityInventoryRevision(rawValue: settlement.inventoryRevision),
                identityRevision: IdentityRevision(rawValue: settlement.identityRevision))
        } else {
            reference = request.identity
            switch record.outcome {
            case .none: state = record.claim == nil ? .reserved : .possiblyDispatched
            case .notDispatched: state = .notDispatched
            case .confirmedSuccess: state = .confirmedSuccessPendingOwner
            case .confirmedRejection: state = .confirmedRejection
            case .partial: state = .partial
            case .unknown: state = .unknown
            }
        }
        return IdentityCertificateRevocationResult(operation: request.operation, identity: reference, state: state,
            portalOperation: record.identity.operation, portalEffect: record.identity.effect, claimID: record.claim?.id)
    }
}


extension IdentitiesRepository: IdentityPresentationInspectionPort {
    public func inspectCertificateRevocation(_ request: IdentityCertificateRevocationRequest) async throws {
        guard schema.version >= PrivateStore.certificateRevocationWriterSchemaVersion,
              let services = certificateRevocation, let accountLease, decisionPort != nil else {
            throw IdentitiesRepositoryFailure.unavailable(scope: request.identity.scope)
        }
        _ = try await prepareCertificateRevocation(request, services: services, accountLease: accountLease)
    }

    public func inspectKeyTransfer(_ request: IdentityCertificateMaterialRequest) async throws -> IdentityKeyTransferReport {
        let identity = request.identity, scope = identity.scope
        try request.validate(at: Self.exportNow)
        let report = try await inspect(identity)
        let revision = try await store.revision(for: scope, generations: identity.generations)
        guard Self.increment(revision.value) == identity.inventoryRevision.rawValue else {
            throw IdentitiesRepositoryFailure.stale(operation: request.operation, scope: scope)
        }
        let raw = try await readRaw(identityID: identity.identityID, scope: scope, generations: identity.generations)
        try await requireCurrentStoreRevision(revision, scope: scope, generations: identity.generations, operation: request.operation)
        try request.validate(at: Self.exportNow)
        guard case .identityKeyBinding(let binding)? = raw?.record,
              binding.identity.revision == identity.identityRevision else {
            return IdentityKeyTransferReport(identity: identity, localLifecycle: nil, policy: .unestablished,
                keyState: report.keyAvailability == .missing ? .missing : .unavailable)
        }

        // The ordinary inspection intentionally suppresses persisted positive assertions.
        // M06 may use the exact owner row to check transfer capability, while the actual
        // protected-key check and final operation still revalidate their own authority.
        let local = binding.identity
        let state: IdentityKeyTransferReport.KeyState
        if local.lifecycleStatus != .active && local.lifecycleStatus != .retainedLocalOnly {
            state = .ineligibleLifecycle
        } else if local.keyAvailability == .missing {
            state = .missing
        } else if local.keyAvailability != .available || local.keyCorrespondence != .verified
                    || binding.certificateMaterialReference == nil {
            state = .unavailable
        } else {
            do {
                let certificate = try await readCertificateMaterial(request)
                let refusal = try await inspectTransferableKey(binding, certificate: certificate.leafDER,
                    identity: identity, operation: request.operation, deadline: request.deadline)
                state = refusal == nil ? .transferable : .intrinsicallyUnsupported
            } catch let failure as Failure where failure.code == .unavailable || failure.code == .userRejected {
                state = .unavailable
            }
        }
        try await requireCurrentStoreRevision(revision, scope: scope, generations: identity.generations, operation: request.operation)
        try request.validate(at: Self.exportNow)
        return IdentityKeyTransferReport(identity: identity, localLifecycle: local.lifecycleStatus,
            policy: binding.exportability, keyState: state)
    }
}

@_spi(PortalComposition)
extension IdentitiesRepository {
    public struct SigningInspection: Sendable, CustomDebugStringConvertible {
        public let binding: IdentityKeyBindingRecord
        public let report: IdentityReport
        public let status: CertificateStatusEvidence

        public var debugDescription: String { "SigningInspection(<redacted>)" }
    }

    /// Reobserve the exact physical key with the established software-key check.
    /// This read applies no export policy and releases its borrow before returning.
    public func inspectForSigning(_ request: IdentityCertificateMaterialRequest, session: SessionLease,
                                  status evaluator: any CertificateStatusEvaluationPort,
                                  wallNow: @Sendable () -> Date) async throws -> SigningInspection {
        let identity = request.identity
        let owner = session.scope
        guard let accountLease, identity.scope == owner.scope,
              identity.generations == ContextGenerations(account: owner.generations.account, team: owner.generations.team),
              request.deadline.instant <= session.deadline.instant else {
            throw IdentitiesRepositoryFailure.stale(operation: request.operation, scope: identity.scope)
        }
        try request.validate(at: Self.exportNow)
        guard try await accountLease(owner, .signingIdentity) == session else {
            throw IdentitiesRepositoryFailure.stale(operation: request.operation, scope: identity.scope)
        }
        let material = try await readCertificateMaterial(request)
        guard let found = try await readRaw(identityID: identity.identityID, scope: identity.scope,
                                           generations: identity.generations),
              case .identityKeyBinding(let binding) = found.record,
              binding.identity.revision == identity.identityRevision,
              binding.identity.lifecycleStatus == .active,
              binding.identity.certificate.revocation.status != .revoked else {
            throw IdentitiesRepositoryFailure.unavailable(scope: identity.scope)
        }
        if let failure = try await inspectTransferableKey(binding, certificate: material.leafDER,
            identity: identity, operation: request.operation, deadline: request.deadline) {
            throw failure
        }
        let evaluated = try await evaluator.evaluateCertificateStatus(.init(
            material: material, operation: request.operation, deadline: request.deadline, requestedAt: wallNow()))
        _ = try await inspect(identity)
        guard try await accountLease(owner, .signingIdentity) == session,
              evaluated.identity == identity, evaluated.certificateID == material.certificateID,
              evaluated.status != .revoked else {
            throw IdentitiesRepositoryFailure.stale(operation: request.operation, scope: identity.scope)
        }
        try request.validate(at: Self.exportNow)
        let previous = binding.identity
        let certificate = previous.certificate
        let metadata = try CertificateMetadata(certificateID: certificate.certificateID,
            publicKeyFingerprint: certificate.publicKeyFingerprint, subject: certificate.subject, issuer: certificate.issuer,
            teamClaim: certificate.teamClaim, remoteCertificateID: certificate.remoteCertificateID, validity: certificate.validity,
            issuerTrust: certificate.issuerTrust, revocation: CertificateRevocationEvidence(
                status: evaluated.status, evidenceLevel: evaluated.evidenceLevel, observedAt: evaluated.observedAt))
        let report = try IdentityReport(identityID: previous.identityID, signingKey: previous.signingKey,
            keyOwner: previous.keyOwner, scope: identity.scope, generations: identity.generations, revision: previous.revision,
            lifecycleStatus: previous.lifecycleStatus, keyAvailability: .available, keyCorrespondence: .verified,
            certificate: metadata, profileMembership: previous.profileMembership, observedAt: wallNow())
        return SigningInspection(binding: binding, report: report, status: evaluated)
    }
}

@_spi(PrivateStore)
extension IdentitiesRepository: CertificateAcquisitionCustody {
    public func stageAcquisition(_ request: IdentityAcquisition, session: SessionLease, machineName: PortalDisplayName,
        usage: PortalCertificateUsage, configurationScope: SettingScope,
        configurationRevision: ConfigurationRevision) async throws -> IdentityLifecycleRecord {
        try request.validate(session: session, at: Self.acquisitionNow)
        let scope = request.scope.scope
        let operation = request.operation
        let generations = Self.acquisitionKeyGenerations(request)
        guard let vault = certificateVault, schema.version >= PrivateStore.certificateAcquisitionWriterSchemaVersion else {
            throw IdentitiesRepositoryFailure.unavailable(scope: scope)
        }
        if let current = try await acquisition(request, session: session) {
            guard let binding = current.acquisitionBinding,
                  binding.machineName == machineName.rawValue, binding.usage == usage.rawValue,
                  binding.configurationScope == configurationScope, binding.configurationRevision == configurationRevision else {
                throw IdentitiesRepositoryFailure.stale(operation: operation, scope: scope)
            }
            // An interrupted Keychain write may already have established this exact key.
            // Reopen it by reference. Never generate a substitute for this operation.
            return current.state == .admitted
                ? try await advanceAcquisition(current, state: .resourceOwned, dispatch: nil, request: request, session: session)
                : current
        }
        var privateKey = Data()
        defer { privateKey.resetBytes(in: 0..<privateKey.count) }
        let csr = try CSRKeyAdapter.generate(name: machineName, usage: usage, privateKey: &privateKey)
        guard let fingerprint = csr.expectedPublicKey else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        let inputID = operation.attemptID.rawValue
        let namespace = VaultNamespaceBinding.signingKeyFingerprint(fingerprint)
        try request.validate(session: session, at: Self.acquisitionNow)
        let key = try await vault.prepareDecodedIdentityReference(inputID: inputID, purpose: .signingKey, namespace: namespace,
            operation: operation, scope: scope, generations: generations, deadline: request.deadline)
        let certificate = try await vault.prepareDecodedIdentityReference(inputID: inputID,
            purpose: .identityCertificateMaterial, namespace: nil, operation: operation, scope: scope,
            generations: generations, deadline: request.deadline)
        let binding = try CertificateAcquisitionBinding(request: csr, keyOwner: request.keyOwner,
            portalGenerations: request.scope.generations, configurationScope: configurationScope,
            configurationRevision: configurationRevision, certificateReference: certificate)
        let draft = IdentityLifecycleDraft(operation: operation, kind: .certificateAcquisition, state: .admitted,
            subjectID: key.id, identityID: nil, identityRevision: nil, inventoryRevision: nil, scope: scope,
            generations: generations, keyReference: key, protectedFile: nil, purpose: nil, format: nil,
            destination: nil, recipientID: nil, consentRequestID: nil, leaseID: nil, terminalReceiptID: nil,
            transitionID: UUID(), acquisitionBinding: binding)
        let revision = try await store.revision(for: scope, generations: generations)
        try request.validate(session: session, at: Self.acquisitionNow)
        let admitted = try await persistLifecycleTransition(draft, batchID: draft.transitionID,
            expectedStoreRevision: revision, expectedRecordRevision: nil, deadline: request.deadline)
        try request.validate(session: session, at: Self.acquisitionNow)
        do {
            let receipt = try await vault.storeDecodedIdentityMaterial(privateKey, inputID: inputID, purpose: .signingKey,
                namespace: namespace, operation: operation, scope: scope, generations: generations, deadline: request.deadline)
            privateKey.resetBytes(in: 0..<privateKey.count)
            guard case .stored(let actual) = receipt.outcome, actual == key else {
                throw Self.stagingFailure(receipt, operation: operation, scope: scope)
            }
        } catch let failure as Failure {
            if ![.partial, .unknown].contains(failure.effectCertainty) {
                let state: IdentityLifecycleState = switch failure.code {
                case .cancelled: .cancelled
                case .deadlineExceeded: .expired
                default: .refused
                }
                _ = try? await advanceAcquisition(admitted.record, state: state, dispatch: nil, request: request, session: session)
            }
            throw failure
        }
        return try await advanceAcquisition(admitted.record, state: .resourceOwned, dispatch: nil, request: request, session: session)
    }

    public func acquisition(_ request: IdentityAcquisition, session: SessionLease) async throws -> IdentityLifecycleRecord? {
        try request.validate(session: session, at: Self.acquisitionNow)
        let value = try await readLifecycleRaw(operation: request.operation, scope: request.scope.scope,
                                               generations: Self.acquisitionKeyGenerations(request))
        try request.validate(session: session, at: Self.acquisitionNow)
        guard let record = value?.record else { return nil }
        guard record.kind == .certificateAcquisition, record.acquisitionBinding?.keyOwner == request.keyOwner,
              record.acquisitionBinding?.portalGenerations == request.scope.generations else {
            throw IdentitiesRepositoryFailure.stale(operation: request.operation, scope: request.scope.scope)
        }
        return record
    }

    public func advanceAcquisition(_ record: IdentityLifecycleRecord, state: IdentityLifecycleState,
        dispatch: CertificateAcquisitionDispatch?, request: IdentityAcquisition, session: SessionLease) async throws
    -> IdentityLifecycleRecord {
        guard state != .terminalConfirmed, let binding = record.acquisitionBinding, let key = record.keyReference,
              try await acquisition(request, session: session) == record else {
            throw IdentitiesRepositoryFailure.stale(operation: request.operation, scope: request.scope.scope)
        }
        if state == .resourceOwned || state == .handoffAuthorized {
            guard let certificateVault else { throw IdentitiesRepositoryFailure.unavailable(scope: record.scope) }
            try await certificateVault.verifyStagedDecodedIdentityKey(key, inputID: request.operation.attemptID.rawValue,
                fingerprint: binding.fingerprint, operation: request.operation, deadline: request.deadline)
        }
        let revision = try await store.revision(for: record.scope, generations: record.generations)
        let proposed = try dispatch.map(binding.binding) ?? binding
        let draft = Self.acquisitionDraft(record, binding: proposed, state: state, revision: nil)
        try request.validate(session: session, at: Self.acquisitionNow)
        return try await persistLifecycleTransition(draft, batchID: draft.transitionID, expectedStoreRevision: revision,
            expectedRecordRevision: record.transitionSequence, deadline: request.deadline).record
    }

    public func activateAcquisition(_ record: IdentityLifecycleRecord, material: IssuedCertificateMaterial,
        request: IdentityAcquisition, session: SessionLease) async throws -> IdentityReference {
        let scope = request.scope.scope
        let operation = request.operation
        guard let vault = certificateVault, let binding = record.acquisitionBinding, let key = record.keyReference,
              [.handoffAuthorized, .outcomeUnknown, .outcomePartial].contains(record.state),
              try await acquisition(request, session: session) == record else {
            throw IdentitiesRepositoryFailure.stale(operation: operation, scope: scope)
        }
        let (command, effect) = try record.issuance(subject: request.scope, deadline: request.deadline)
        let validated = try PortalReceipt(command: command, effect: effect, effectReceipt: material.receipt.effectReceipt,
                                          resourceResults: material.receipt.resourceResults)
        guard validated == material.receipt else {
            throw IdentitiesRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
        }

#if DEBUG
        let anchors = acquisitionTestAnchors
#else
        let anchors: [Data] = []
#endif
        let observedAt = Date()
        let (certificate, bundle) = try CSRKeyAdapter.verify(material, against: binding, at: observedAt, fixtureAnchors: anchors)
        let generations = record.generations
        let identityID = IdentityID(record.subjectID)
        let report = try IdentityReport(identityID: identityID,
            signingKey: SigningIdentityKey(certificateID: certificate.certificateID, keyID: KeyID(record.subjectID),
                publicKeyFingerprint: binding.fingerprint, accountTeam: material.resource.accountTeam),
            keyOwner: binding.keyOwner, scope: scope, generations: generations, revision: IdentityRevision(rawValue: 1),
            lifecycleStatus: .active, keyAvailability: .available, keyCorrespondence: .verified, certificate: certificate,
            profileMembership: IdentityProfileMembership(status: .unknown, profileIDs: []), observedAt: observedAt)
        try request.validate(session: session, at: Self.acquisitionNow)
        try await vault.verifyAcquiredIdentityKey(key, inputID: operation.attemptID.rawValue, fingerprint: binding.fingerprint,
            certificate: material.leafDER, operation: operation, deadline: request.deadline)
        try request.validate(session: session, at: Self.acquisitionNow)
        let certificateWrite = try await vault.storeDecodedIdentityMaterial(bundle.encodedForVault(), inputID: operation.attemptID.rawValue,
            purpose: .identityCertificateMaterial, namespace: nil, operation: operation, scope: scope,
            generations: generations, deadline: request.deadline)
        guard case .stored(let staged) = certificateWrite.outcome, staged == binding.certificateReference else {
            throw Self.stagingFailure(certificateWrite, operation: operation, scope: scope)
        }
        try await validateProposedCertificateMaterial(staged, identity: report, operation: operation, deadline: request.deadline)
        let revision = try await store.revision(for: scope, generations: generations)
        let next = try revision.successor()
        guard let inventoryRevision = Self.increment(next.value), let sequence = Self.increment(record.transitionSequence) else {
            throw IdentitiesRepositoryFailure.invalid(operation: operation, scope: scope)
        }
        let draft = Self.acquisitionDraft(record, binding: binding, state: .terminalConfirmed, revision: inventoryRevision)
        let batchID = draft.transitionID
        let terminal = try Self.makeLifecycleRecord(draft, sequence: sequence, expectedStoreRevision: revision,
            expectedRecordRevision: record.transitionSequence, batchID: batchID, committedStoreRevision: next.value)
        let identity = try IdentityKeyBindingRecord(identity: report, keyReference: key, certificateMaterialReference: staged)
        let plan = try OwnerMutationPlan(id: batchID, owner: .identities, operation: operation, scope: scope,
            generations: generations, deadline: request.deadline,
            mutations: [.upsert(.identityKeyBinding(identity)), .upsert(.identityLifecycle(terminal))])
        let reference = try terminal.publishedAcquisition()
        try request.validate(session: session, at: Self.acquisitionNow)
        do {
            let committed = try await store.commitCertificateAcquisitionMutation(plan, expectedRevision: revision)
            if case .committed = committed.disposition { return reference }
        } catch let failure as Failure where failure.code == .unknownOutcome || failure.code == .cancelled {
            // No second write. An exact durable read distinguishes loss of the reply from loss of the commit.
        }
        let reconciled = await Task.detached { [self] in
            do {
                let current = try await readLifecycleRaw(operation: operation, scope: scope, generations: generations)
                let published = try await readRaw(identityID: identityID, scope: scope, generations: generations)
                return current?.record == terminal && published?.record == .identityKeyBinding(identity)
            } catch { return false }
        }.value
        guard reconciled else { throw IdentitiesRepositoryFailure.make(.unknownOutcome, operation: operation, scope: scope) }
        return reference
    }

    private static func acquisitionDraft(_ record: IdentityLifecycleRecord, binding: CertificateAcquisitionBinding,
        state: IdentityLifecycleState, revision: UInt64?) -> IdentityLifecycleDraft {
        IdentityLifecycleDraft(operation: record.operation, kind: .certificateAcquisition, state: state,
            subjectID: record.subjectID, identityID: revision.map { _ in IdentityID(record.subjectID) },
            identityRevision: revision.map { _ in 1 }, inventoryRevision: revision, scope: record.scope,
            generations: record.generations, keyReference: record.keyReference, protectedFile: nil, purpose: nil,
            format: nil, destination: nil, recipientID: nil, consentRequestID: nil, leaseID: nil,
            terminalReceiptID: revision.flatMap { _ in binding.dispatch?.effectID.rawValue },
            transitionID: UUID(), acquisitionBinding: binding)
    }

    private static var acquisitionNow: MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }

    private static func acquisitionKeyGenerations(_ request: IdentityAcquisition) -> ContextGenerations {
        ContextGenerations(account: request.scope.generations.account, team: request.scope.generations.team)
    }
}
