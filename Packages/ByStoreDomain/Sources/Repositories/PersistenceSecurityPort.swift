import Foundation

enum PersistenceContractFailure {
    static func make(
        _ code: FailureCode,
        operation: OperationIdentity? = nil,
        scope: Scope? = nil,
        certainty: EffectCertainty = .unavailable,
        phase: FailurePhase = .validating
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: code == .cancelled ? .cancellation : .persistence,
                code: code,
                phase: phase,
                retry: code == .unknownOutcome ? .afterReconciliation : .never,
                effectCertainty: certainty,
                recoveryAction: code == .unknownOutcome ? .reconcileEffect : .none
            ),
            operationID: operation?.operationID,
            attemptID: operation?.attemptID,
            scope: scope
        )
    }

    static func invalid(_ operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(.invalidInput, operation: operation, scope: scope)
    }

    static func stale(_ operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(.staleGeneration, operation: operation, scope: scope)
    }

    static func expired(_ operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(.deadlineExceeded, operation: operation, scope: scope)
    }

    static func cancelled(_ operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(.cancelled, operation: operation, scope: scope, certainty: .cancelled)
    }
}

/// Stable identity for this installation's private store schema.
public struct StoreSchemaID: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: UUID

    public init(rawValue: UUID) {
        self.rawValue = rawValue
    }

    public var description: String { "StoreSchemaID(<redacted>)" }
    public var debugDescription: String { description }
}

/// The accepted schema version and oldest version that this implementation can read.
public struct StoreSchema: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: StoreSchemaID
    public let version: UInt32
    public let minimumReadableVersion: UInt32

    public init(id: StoreSchemaID, version: UInt32, minimumReadableVersion: UInt32) throws {
        guard version > 0,
              minimumReadableVersion > 0,
              minimumReadableVersion <= version else {
            throw PersistenceContractFailure.invalid()
        }
        self.id = id
        self.version = version
        self.minimumReadableVersion = minimumReadableVersion
    }

    public func canRead(version candidate: UInt32) -> Bool {
        candidate >= minimumReadableVersion && candidate <= version
    }

    public var description: String { "StoreSchema(<redacted>)" }
    public var debugDescription: String { description }
}

/// Monotonic revision of one private-store schema, scope, and frozen owner generation.
public struct StoreRevision: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let schemaID: StoreSchemaID
    public let schemaVersion: UInt32
    public let scope: Scope
    public let generations: ContextGenerations
    public let value: UInt64

    public init(
        schemaID: StoreSchemaID,
        schemaVersion: UInt32,
        scope: Scope,
        generations: ContextGenerations,
        value: UInt64
    ) throws {
        guard schemaVersion > 0,
              Self.generationsFit(generations, scope: scope) else {
            throw PersistenceContractFailure.invalid(scope: scope)
        }
        self.schemaID = schemaID
        self.schemaVersion = schemaVersion
        self.scope = scope
        self.generations = generations
        self.value = value
    }

    public func validate(
        schema: StoreSchema,
        scope expectedScope: Scope,
        generations expectedGenerations: ContextGenerations
    ) throws {
        guard schemaID == schema.id, schemaVersion == schema.version else {
            throw PersistenceContractFailure.stale(scope: expectedScope)
        }
        guard scope == expectedScope, generations == expectedGenerations else {
            throw PersistenceContractFailure.stale(scope: expectedScope)
        }
    }

    public func successor() throws -> Self {
        let (next, overflow) = value.addingReportingOverflow(1)
        guard !overflow else {
            throw PersistenceContractFailure.make(.invariantViolation, scope: scope)
        }
        return try Self(
            schemaID: schemaID,
            schemaVersion: schemaVersion,
            scope: scope,
            generations: generations,
            value: next
        )
    }

    static func generationsFit(_ generations: ContextGenerations, scope: Scope) -> Bool {
        (generations.account == nil || scope.accountID != nil)
            && (generations.session == nil || scope.accountID != nil)
            && (generations.team == nil || (scope.accountID != nil && scope.teamID != nil))
            && (generations.device == nil || scope.deviceID != nil)
            && (generations.pairing == nil || scope.deviceID != nil)
    }

    public var description: String { "StoreRevision(<redacted>)" }
    public var debugDescription: String { description }
}

/// Open result keeps locked, corrupt, unsupported, and migration-required stores explicit.
/// None of these states authorizes creating an empty replacement store.
public enum StoreReadiness: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case ready(StoreRevision)
    case locked(Failure)
    case unavailable(Failure)
    case corrupt(Failure)
    case unsupportedSchema(actualVersion: UInt32)
    case migrationRequired(actualVersion: UInt32)

    public var revision: StoreRevision? {
        guard case .ready(let revision) = self else { return nil }
        return revision
    }

    public var description: String {
        switch self {
        case .ready: "StoreReadiness(ready)"
        case .locked: "StoreReadiness(locked)"
        case .unavailable: "StoreReadiness(unavailable)"
        case .corrupt: "StoreReadiness(corrupt)"
        case .unsupportedSchema: "StoreReadiness(unsupportedSchema)"
        case .migrationRequired: "StoreReadiness(migrationRequired)"
        }
    }

    public var debugDescription: String { description }
}

/// Domain owner of an allowlisted private-store record.
public enum StoreOwner: String, CaseIterable, Hashable, Sendable {
    case configuration
    case accounts
    case anisette
    case identities
    case provisioning
    case portal
    case devices
    case appManagement
    case catalog
    case artifacts
    case backups
    case operations
    case notifications
    case widgets
    case accountTransfer
    case persistenceSecurity
    case diagnostics
}

/// Closed record-key vocabulary. It cannot carry arbitrary field names or serialized objects.
public enum StoreRecordKey: Hashable, Sendable {
    case configuration(ConfigSnapshotID)
    case configurationRetention(UUID)
    case account(AccountID)
    case teamMembership(TeamMembershipID)
    case session(SessionID)
    case provider(ProviderStateID)
    case identity(IdentityID)
    /// M06's operation-keyed lifecycle snapshot. The case is private-store SPI so generic
    /// clients cannot manufacture owner recovery authority through an ordinary M17 batch.
    @_spi(PrivateStore) case identityLifecycle(OperationIdentity)
    case profileSet(operation: OperationIdentity, revision: UInt64)
    @_spi(PrivateStore) case provisioningProfile(scope: Scope, generations: ContextGenerations, profile: ProfileID)
    case portalAppID(PortalResourceKey)
    @_spi(PrivateStore) case portalRegistration(M05RegistrationContext)
    case portalSnapshot(scope: Scope, kind: PortalResourceKind, revision: PortalSnapshotRevision)
    case device(DeviceID)
    case pairing(PairingRecordIdentity)
    case installedApplication(InstalledAppID)
    case catalogApplication(SourceApplicationKey)
    @_spi(PrivateStore) case catalogOwner(InstallationID, CatalogOwnerKey)
    case artifact(ArtifactID)
    @_spi(PrivateStore) case artifactOwner(scope: Scope, generations: ContextGenerations, subject: ArtifactOwnerNaturalKey)
    case signingArtifact(SigningArtifactID)
    case backup(BackupID)
    @_spi(PrivateStore) case backupMaterial(BackupMaterialKey)
    case operation(OperationID)
    case notification(RequestID)
    case widget(WidgetProjectionIdentity)
    @_spi(PrivateStore) case diagnostic(DiagnosticRecordKey)
    case m17DatabaseMaintenance(InstallationID)

    public var owner: StoreOwner {
        switch self {
        case .configuration, .configurationRetention: .configuration
        case .account, .teamMembership, .session: .accounts
        case .provider: .anisette
        case .identity: .identities
        case .identityLifecycle: .identities
        case .profileSet, .provisioningProfile: .provisioning
        case .portalAppID, .portalSnapshot, .portalRegistration: .portal
        case .device, .pairing: .devices
        case .installedApplication: .appManagement
        case .catalogApplication, .catalogOwner: .catalog
        case .artifact, .signingArtifact, .artifactOwner: .artifacts
        case .backup, .backupMaterial: .backups
        case .operation: .operations
        case .notification: .notifications
        case .widget: .widgets
        case .diagnostic: .diagnostics
        case .m17DatabaseMaintenance: .persistenceSecurity
        }
    }
}

/// M06's operation classes have distinct handoff policies even when they use the same M17
/// protected-file adapter. These values describe owner lifecycle facts; they are not effect
/// authority and do not execute import, export, key-copy, or cleanup operations.
@_spi(PrivateStore)
public enum IdentityLifecycleKind: String, Hashable, Sendable {
    case keyRetirement
    case protectedIdentityFile
    case portableExport
    case protectedKeyCopy
    case encryptedCandidateTransfer
    case pkcs12Import
    case certificateAcquisition
}

/// Protected, non-authorizing evidence for the existing M06 lifecycle record. The key is
/// carried by that record; both references are recorded before either vault write is submitted.
@_spi(PrivateStore)
public struct IdentityImportStagingBinding: Hashable, Codable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let candidateID: UUID
    public let candidateRevision: UInt64
    public let signingKey: SigningIdentityKey
    public let certificateReference: SecretRef
    public let inputDigest: SHA256Digest
    public let risks: [IdentityImportRisk]
    public let validityNotBefore: Date
    public let validityNotAfter: Date
    /// An in-process candidate cannot be resumed after a restart. This is only an exact
    /// comparison against the live candidate, never a durable deadline or authority.
    public let candidateDeadlineUptime: UInt64

    public init(candidateID: UUID, candidateRevision: UInt64, signingKey: SigningIdentityKey,
                certificateReference: SecretRef, inputDigest: SHA256Digest, risks: [IdentityImportRisk],
                validity: CertificateValidity, deadline: MonotonicDeadline) {
        self.candidateID = candidateID
        self.candidateRevision = candidateRevision
        self.signingKey = signingKey
        self.certificateReference = certificateReference
        self.inputDigest = inputDigest
        self.risks = risks
        validityNotBefore = validity.notBefore
        validityNotAfter = validity.notAfter
        candidateDeadlineUptime = deadline.instant.uptimeNanoseconds
    }

    public var description: String { "IdentityImportStagingBinding(<redacted>)" }
    public var debugDescription: String { description }
}

/// Persisted M06 lifecycle state. Unknown and partial outcomes remain nonterminal recovery
/// states; only a terminal owner record can support the exact hold decision defined by CON-M06.
@_spi(PrivateStore)
public enum IdentityLifecycleState: String, Hashable, Sendable {
    case admitted
    case resourceOwned
    case destinationAdmitted
    case consentConsumed
    case leaseBound
    case leaseClaimed
    case handoffAuthorized
    case outcomeUnknown
    case outcomePartial
    case terminalConfirmed
    case refused
    case cancelled
    case expired
    case revoked
    case cleanupPending
    case cleaned
}

/// Exact, redacted M06 owner evidence persisted as one operation-keyed snapshot in the existing
/// M17 OwnerRecord table. Secret bytes, paths, bearer credentials, passphrases, and handles are
/// intentionally excluded. The owning repository validates state transitions and CAS before
/// constructing this value; SPI prevents ordinary M17 consumers from asserting lifecycle state.
@_spi(PrivateStore)
public struct IdentityLifecycleRecord: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let operation: OperationIdentity
    public let kind: IdentityLifecycleKind
    public let state: IdentityLifecycleState
    public let subjectID: UUID
    public let identityID: IdentityID?
    public let identityRevision: UInt64?
    public let inventoryRevision: UInt64?
    public let scope: Scope
    public let generations: ContextGenerations
    public let keyReference: SecretRef?
    public let protectedFile: ProtectedFileReference?
    public let importBinding: IdentityImportStagingBinding?
    public let acquisitionBinding: CertificateAcquisitionBinding?
    public let purpose: String?
    /// Closed export/container format captured from the M06 admission. This is a stable raw
    /// value in persistence so older lifecycle payloads can remain readable when the field is
    /// absent; new protected export and key-copy requests must bind it explicitly.
    public let format: String?
    public let destination: String?
    public let recipientID: UUID?
    public let consentRequestID: UUID?
    public let leaseID: UUID?
    public let terminalReceiptID: UUID?
    public let transitionID: UUID
    public let transitionSequence: UInt64
    public let commitBatchID: UUID
    public let requestDigest: String
    public let committedStoreRevision: UInt64

    @_spi(PrivateStore)
    public init(
        operation: OperationIdentity,
        kind: IdentityLifecycleKind,
        state: IdentityLifecycleState,
        subjectID: UUID,
        identityID: IdentityID?,
        identityRevision: UInt64?,
        inventoryRevision: UInt64?,
        scope: Scope,
        generations: ContextGenerations,
        keyReference: SecretRef?,
        protectedFile: ProtectedFileReference?,
        purpose: String?,
        format: String?,
        destination: String?,
        recipientID: UUID?,
        consentRequestID: UUID?,
        leaseID: UUID?,
        terminalReceiptID: UUID?,
        transitionID: UUID,
        transitionSequence: UInt64,
        commitBatchID: UUID,
        requestDigest: String,
        committedStoreRevision: UInt64,
        importBinding: IdentityImportStagingBinding? = nil,
        acquisitionBinding: CertificateAcquisitionBinding? = nil
    ) throws {
        let validGenerations =
            (generations.account == nil || scope.accountID != nil)
                && (generations.session == nil || scope.accountID != nil)
                && (generations.team == nil || (scope.accountID != nil && scope.teamID != nil))
                && (generations.device == nil || scope.deviceID != nil)
                && (generations.pairing == nil || scope.deviceID != nil)
        guard validGenerations,
              subjectID != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
              transitionID != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
              transitionSequence > 0,
              commitBatchID != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
              committedStoreRevision > 0,
              requestDigest.utf8.count == 64,
              requestDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              (identityID == nil) == (identityRevision == nil),
              identityRevision.map({ $0 > 0 }) ?? true,
              inventoryRevision.map({ $0 > 0 }) ?? true else {
            throw PersistenceContractFailure.invalid(operation, scope: scope)
        }
        if let identityID {
            guard identityID.rawValue == subjectID,
                  identityRevision != nil,
                  inventoryRevision != nil else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
        } else {
            guard protectedFile?.id == subjectID || keyReference?.id == subjectID else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
        }
        if let keyReference {
            try keyReference.validate(
                owner: .identities,
                purpose: .signingKey,
                scope: scope,
                generations: generations,
                protectionClass: .signingKey
            )
        }
        if let protectedFile {
            guard protectedFile.owner == .identities,
                  protectedFile.operation == operation,
                  protectedFile.scope == scope,
                  protectedFile.generations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        }
        if (kind != .pkcs12Import && importBinding != nil) || (kind != .certificateAcquisition && acquisitionBinding != nil) {
            throw PersistenceContractFailure.invalid(operation, scope: scope)
        }
        if let format {
            guard ExportProtection.Format(rawValue: format) != nil else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
        }
        switch kind {
        case .pkcs12Import:
            guard identityID == nil, inventoryRevision == nil, scope.accountID != nil, scope.teamID != nil,
                  scope.deviceID == nil, scope.appID == nil, scope.sourceID == nil,
                  let keyReference, let importBinding,
                  importBinding.candidateRevision == 1, importBinding.inputDigest.bytes.count == 32,
                  importBinding.signingKey.keyID.rawValue == importBinding.candidateID,
                  importBinding.signingKey.accountTeam?.accountID == scope.accountID,
                  importBinding.signingKey.accountTeam?.appleTeamID == scope.teamID,
                  importBinding.risks.map(\.rawValue) == importBinding.risks.map(\.rawValue).sorted(),
                  Set(importBinding.risks).count == importBinding.risks.count,
                  protectedFile == nil, purpose == nil, format == nil, destination == nil,
                  recipientID == nil, leaseID == nil,
                  importBinding.validityNotBefore.timeIntervalSince1970.isFinite,
                  importBinding.validityNotAfter.timeIntervalSince1970.isFinite,
                  importBinding.validityNotBefore < importBinding.validityNotAfter,
                  importBinding.candidateDeadlineUptime > 0,
                  [.admitted, .resourceOwned, .consentConsumed, .outcomeUnknown, .outcomePartial, .cancelled,
                   .expired, .refused, .cleanupPending, .cleaned, .terminalConfirmed].contains(state),
                  (state != .consentConsumed && state != .terminalConfirmed) || consentRequestID != nil,
                  state != .terminalConfirmed || terminalReceiptID == commitBatchID,
                  state == .terminalConfirmed || terminalReceiptID == nil,
                  (state != .admitted && state != .resourceOwned) || consentRequestID == nil,
                  keyReference.id == subjectID else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            try importBinding.certificateReference.validate(
                owner: .identities, purpose: .identityCertificateMaterial, scope: scope,
                generations: generations, protectionClass: .identityCertificateMaterial
            )
        case .certificateAcquisition:
            guard let keyReference, let acquisitionBinding, keyReference.id == subjectID,
                  protectedFile == nil, purpose == nil, format == nil, destination == nil,
                  recipientID == nil, consentRequestID == nil, leaseID == nil,
                  [.admitted, .resourceOwned, .handoffAuthorized, .outcomeUnknown, .outcomePartial,
                   .refused, .cancelled, .expired, .terminalConfirmed].contains(state),
                  ![.admitted, .resourceOwned].contains(state) || acquisitionBinding.dispatch == nil,
                  ![.handoffAuthorized, .outcomeUnknown, .outcomePartial, .terminalConfirmed].contains(state)
                    || acquisitionBinding.dispatch != nil,
                  (state == .terminalConfirmed) == (identityID != nil),
                  state == .terminalConfirmed || (inventoryRevision == nil && terminalReceiptID == nil),
                  state != .terminalConfirmed || (identityRevision == 1
                      && terminalReceiptID == acquisitionBinding.dispatch?.effectID.rawValue) else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            try acquisitionBinding.validate(scope: scope, generations: generations, operation: operation)
        case .keyRetirement:
            guard let identityID, keyReference != nil, protectedFile == nil,
                  identityRevision != nil, inventoryRevision != nil, state == .revoked,
                  terminalReceiptID != nil else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            _ = identityID
        case .protectedIdentityFile:
            guard identityID != nil || protectedFile != nil else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            if [.resourceOwned, .terminalConfirmed, .outcomeUnknown, .outcomePartial,
                .cleanupPending, .cleaned].contains(state), protectedFile == nil {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            if [.terminalConfirmed, .outcomeUnknown, .outcomePartial].contains(state),
               terminalReceiptID == nil {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
        case .portableExport, .protectedKeyCopy:
            guard identityID != nil,
                  keyReference != nil,
                  purpose == kind.rawValue,
                  format == ExportProtection.Format.pkcs12Identity.rawValue else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            if let destination {
                guard ExportProtection.Destination(rawValue: destination) != nil,
                      let recipientID,
                      recipientID != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)) else {
                    throw PersistenceContractFailure.invalid(operation, scope: scope)
                }
            } else if recipientID != nil {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            if consentRequestID != nil, destination == nil || recipientID == nil {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            if leaseID != nil, consentRequestID == nil {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            if [.destinationAdmitted, .consentConsumed, .leaseBound, .leaseClaimed,
                .handoffAuthorized, .terminalConfirmed].contains(state),
               destination == nil || recipientID == nil {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            if [.consentConsumed, .leaseBound, .leaseClaimed, .handoffAuthorized,
                .terminalConfirmed].contains(state) {
                guard consentRequestID != nil else {
                    throw PersistenceContractFailure.invalid(operation, scope: scope)
                }
            }
            if [.leaseBound, .leaseClaimed, .handoffAuthorized, .terminalConfirmed].contains(state) {
                guard leaseID != nil else {
                    throw PersistenceContractFailure.invalid(operation, scope: scope)
                }
            }
            if [.handoffAuthorized, .terminalConfirmed].contains(state), protectedFile == nil {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            if [.terminalConfirmed, .outcomeUnknown, .outcomePartial].contains(state) {
                guard terminalReceiptID != nil else {
                    throw PersistenceContractFailure.invalid(operation, scope: scope)
                }
            }
        case .encryptedCandidateTransfer:
            guard identityID == nil,
                  (keyReference != nil || protectedFile != nil),
                  purpose == ProtectedValuePurpose.accountTransfer.rawValue,
                  format == ExportProtection.Format.accountTransfer.rawValue else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            if let destination {
                guard ExportProtection.Destination(rawValue: destination) != nil,
                      let recipientID,
                      recipientID != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)) else {
                    throw PersistenceContractFailure.invalid(operation, scope: scope)
                }
            } else if recipientID != nil {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            if consentRequestID != nil, destination == nil || recipientID == nil {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            if leaseID != nil, consentRequestID == nil {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            if [.destinationAdmitted, .consentConsumed, .leaseBound, .leaseClaimed,
                .handoffAuthorized, .terminalConfirmed].contains(state),
               destination == nil || recipientID == nil {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            if [.consentConsumed, .leaseBound, .leaseClaimed, .handoffAuthorized,
                .terminalConfirmed].contains(state), consentRequestID == nil {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            if [.leaseBound, .leaseClaimed, .handoffAuthorized, .terminalConfirmed].contains(state),
               leaseID == nil {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            if [.handoffAuthorized, .terminalConfirmed].contains(state), protectedFile == nil {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
            if state == .terminalConfirmed || state == .outcomeUnknown || state == .outcomePartial {
                guard terminalReceiptID != nil else {
                    throw PersistenceContractFailure.invalid(operation, scope: scope)
                }
            }
        }
        self.operation = operation
        self.kind = kind
        self.state = state
        self.subjectID = subjectID
        self.identityID = identityID
        self.identityRevision = identityRevision
        self.inventoryRevision = inventoryRevision
        self.scope = scope
        self.generations = generations
        self.keyReference = keyReference
        self.protectedFile = protectedFile
        self.importBinding = importBinding
        self.acquisitionBinding = acquisitionBinding
        self.purpose = purpose
        self.format = format
        self.destination = destination
        self.recipientID = recipientID
        self.consentRequestID = consentRequestID
        self.leaseID = leaseID
        self.terminalReceiptID = terminalReceiptID
        self.transitionID = transitionID
        self.transitionSequence = transitionSequence
        self.commitBatchID = commitBatchID
        self.requestDigest = requestDigest
        self.committedStoreRevision = committedStoreRevision
    }

    public var description: String { "IdentityLifecycleRecord(<redacted>)" }
    public var debugDescription: String { description }
}

/// Strongly typed records that may cross the private M17 store boundary.
/// Ephemeral device/service handles, OS background assertions, and JIT grants are intentionally absent.
public enum OwnerStoreRecord: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case configuration(ConfigSnapshot)
    case configurationRetention(ConfigurationRetainedReference)
    case account(AccountRecord)
    case teamMembership(TeamMembershipSnapshot)
    case session(AuthenticationSessionRecord)
    case provider(ProviderStateSnapshot)
    /// Legacy identity metadata that predates an exact protected-key binding. Reads remain
    /// conservative because this record cannot prove that a private key is still available.
    case identity(IdentityReport)
    /// M06's durable identity record. The SecretRef is metadata only; bytes and key handles stay
    /// in the protected vault. New writes bind it atomically with the identity report.
    case identityKeyBinding(IdentityKeyBindingRecord)
    /// M06 lifecycle facts persisted through the existing M17 owner-record/CAS boundary.
    /// This is deliberately private-store SPI; only the M06 repository may create it.
    @_spi(PrivateStore) case identityLifecycle(IdentityLifecycleRecord)
    case profileSet(ProfileSet)
    @_spi(PrivateStore) case provisioningProfile(ProvisioningProfileRecord)
    @_spi(PrivateStore) case provisioningAuthorization(ProvisioningAuthorizationRecord)
    case portalSnapshot(PortalSnapshot)
    case portalAppID(PortalAppIDRecord)
    @_spi(PrivateStore) case portalRegistration(M05DeviceRegistrationState)
    case device(DeviceIdentitySnapshot)
    case pairing(PairingRecordRef)
    case installedApplication(InstalledApplicationRecord)
    case catalogApplication(SourceApplication)
    @_spi(PrivateStore) case catalogOwner(InstallationID, CatalogOwnerRecord)
    case artifact(ArtifactRef)
    @_spi(PrivateStore) case artifactOwnership(ArtifactOwnershipRecord)
    case signingArtifact(SigningArtifact)
    case backup(BackupManifest)
    @_spi(PrivateStore) case backupOwner(BackupOwnerRecord)
    case operation(OperationSnapshot)
    case notificationProjection(NotificationProjection)
    case widgetProjection(WidgetProjection)
    @_spi(PrivateStore) case diagnostic(DiagnosticOwnerRecord)
    case m17DatabaseMaintenance(M17DatabaseMaintenanceState)

    public var owner: StoreOwner {
        switch self {
        case .configuration, .configurationRetention: .configuration
        case .account, .teamMembership, .session: .accounts
        case .provider: .anisette
        case .identity, .identityKeyBinding: .identities
        case .identityLifecycle: .identities
        case .profileSet, .provisioningProfile, .provisioningAuthorization: .provisioning
        case .portalAppID, .portalSnapshot, .portalRegistration: .portal
        case .device, .pairing: .devices
        case .installedApplication: .appManagement
        case .catalogApplication, .catalogOwner: .catalog
        case .artifact, .signingArtifact, .artifactOwnership: .artifacts
        case .backup, .backupOwner: .backups
        case .operation: .operations
        case .notificationProjection: .notifications
        case .widgetProjection: .widgets
        case .diagnostic: .diagnostics
        case .m17DatabaseMaintenance: .persistenceSecurity
        }
    }

    public var key: StoreRecordKey {
        switch self {
        case .configuration(let value): .configuration(value.id)
        case .configurationRetention(let value): .configurationRetention(value.id)
        case .account(let value): .account(value.reference.accountID)
        case .teamMembership(let value): .teamMembership(value.reference.membershipID)
        case .session(let value): .session(value.reference.sessionID)
        case .provider(let value): .provider(value.stateID)
        case .identity(let value): .identity(value.identityID)
        case .identityKeyBinding(let value): .identity(value.identity.identityID)
        case .identityLifecycle(let value): .identityLifecycle(value.operation)
        case .profileSet(let value): .profileSet(operation: value.operation, revision: value.revision)
        case .provisioningProfile(let value):
            .provisioningProfile(scope: value.file.scope, generations: value.file.generations, profile: value.profile.profileID)
        case .provisioningAuthorization(let value):
            .profileSet(operation: value.profiles.operation, revision: value.profiles.revision)
        case .portalAppID(let value): .portalAppID(value.descriptor.key)
        case .portalRegistration(let value): .portalRegistration(value.context)
        case .portalSnapshot(let value): .portalSnapshot(scope: value.scope.scope, kind: value.kind, revision: value.revision)
        case .device(let value): .device(value.peer.deviceID)
        case .pairing(let value): .pairing(value.identity)
        case .installedApplication(let value): .installedApplication(value.installedApplicationID)
        case .catalogApplication(let value): .catalogApplication(value.key)
        case .catalogOwner(let installation, let value): .catalogOwner(installation, value.key)
        case .artifact(let value): .artifact(value.id)
        case .artifactOwnership(let value): value.key
        case .signingArtifact(let value): .signingArtifact(value.id)
        case .backup(let value): .backup(value.id)
        case .backupOwner(let value): value.key
        case .operation(let value): .operation(value.operationID)
        case .notificationProjection(let value): .notification(value.idempotencyKey)
        case .widgetProjection(let value): .widget(value.identity)
        case .diagnostic(let value): .diagnostic(value.identity)
        case .m17DatabaseMaintenance(let value): .m17DatabaseMaintenance(value.scope.installationID)
        }
    }

    /// Reject a well-formed owner value bound to a different operation or current scope.
    public func validate(
        owner expectedOwner: StoreOwner,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations
    ) throws {
        guard owner == expectedOwner else {
            throw PersistenceContractFailure.make(.userRejected, operation: operation, scope: scope)
        }
        switch self {
        case .configuration(let value):
            guard value.scope.scope == scope else { throw PersistenceContractFailure.stale(operation, scope: scope) }
        case .configurationRetention(let value):
            guard value.scope == scope,
                  value.generations == generations,
                  value.operation == operation else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .account(let value):
            guard value.installationID == scope.installationID,
                  value.reference.accountID == scope.accountID,
                  value.reference.generation == generations.account else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .teamMembership(let value):
            guard value.reference.accountTeam.accountID == scope.accountID else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .session(let value):
            guard value.reference.accountID == scope.accountID,
                  value.reference.accountGeneration == generations.account,
                  value.reference.sessionGeneration == generations.session else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .provider(let value):
            let storageScope = try value.scope.protectedStorageScope()
            guard storageScope.installationID == scope.installationID,
                  storageScope.accountID == scope.accountID,
                  value.protectedGenerations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .identity(let value):
            guard value.scope == scope, value.generations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .identityKeyBinding(let value):
            guard value.identity.scope == scope,
                  value.identity.generations == generations,
                  value.keyReference.scope == scope,
                  value.keyReference.generations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .identityLifecycle(let value):
            guard value.scope == scope,
                  value.generations == generations,
                  value.operation == operation else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .profileSet(let value):
            guard value.scope.scope == scope, value.scope.generations == generations,
                  value.operation == operation else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .provisioningProfile(let value):
            guard value.file.scope == scope, value.file.generations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .provisioningAuthorization(let value):
            guard value.profiles.scope.scope == scope, value.profiles.scope.generations == generations,
                  value.profiles.operation == operation else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .portalAppID(let value):
            guard value.scope.scope == scope, value.scope.generations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .portalRegistration(let value):
            let binding = value.context
            let expected = ContextGenerations(account: binding.accountGeneration, team: binding.teamGeneration,
                                               device: binding.deviceGeneration)
            guard binding.scope == scope, expected == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .portalSnapshot(let value):
            guard value.scope.scope == scope, value.scope.generations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .device(let value):
            guard value.peer.deviceID == scope.deviceID else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .pairing(let value):
            guard value.scope == scope, value.generations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .installedApplication(let value):
            guard value.scope == scope else { throw PersistenceContractFailure.stale(operation, scope: scope) }
        case .catalogApplication(let value):
            guard value.key.sourceID == scope.sourceID else { throw PersistenceContractFailure.stale(operation, scope: scope) }
        case .catalogOwner(let installation, let value):
            guard scope.installationID == installation else { throw PersistenceContractFailure.stale(operation, scope: scope) }
            try value.validate(operation: operation, scope: scope, generations: generations)
        case .artifact:
            break // Legacy rows carry no proof of the physical owner binding.
        case .artifactOwnership(let value):
            guard value.file.scope == scope, value.file.generations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .signingArtifact(let value):
            guard value.operation == operation else { throw PersistenceContractFailure.stale(operation, scope: scope) }
        case .backup(let value):
            guard value.scope == scope, value.generations == generations,
                  value.operation == operation else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .backupOwner(let value):
            guard value.scope == scope, value.generations == generations, value.lastMutation == operation else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .operation(let value):
            guard value.operationID == operation.operationID,
                  value.attemptID == operation.attemptID,
                  value.scope == scope,
                  value.generations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .notificationProjection(let value):
            guard value.context.scope == scope, value.context.generations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .diagnostic(let value):
            guard value.identity.scope == scope, value.generations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
            if case .retainedExport(let file) = value.content, file.operation != operation {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .widgetProjection(let value):
            guard value.context.scope == scope, value.context.generations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .m17DatabaseMaintenance(let value):
            guard value.scope == scope,
                  M17DatabaseMaintenanceState.isInstallationScope(scope),
                  generations == ContextGenerations() else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        }
    }

    public var description: String { "OwnerStoreRecord(<redacted>)" }
    public var debugDescription: String { description }
}

/// Reconstructible private Portal metadata. A tombstone retains the exact identity and
/// last observation. Neither state authorizes a remote operation or a signing identity.
public struct PortalAppIDRecord: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: AccountTeamScope
    public let descriptor: PortalAppIDDescriptor
    public let observedAt: Date
    public let tombstoned: Bool

    public init(scope: AccountTeamScope, descriptor: PortalAppIDDescriptor, observedAt: Date, tombstoned: Bool) throws {
        guard let teamID = scope.teamID,
              descriptor.key.accountTeam == AccountTeamKey(accountID: scope.accountID, appleTeamID: teamID),
              descriptor.key.kind == .appID else {
            throw PersistenceContractFailure.make(.invalidInput, scope: scope.scope)
        }
        self.scope = scope
        self.descriptor = descriptor
        self.observedAt = observedAt
        self.tombstoned = tombstoned
    }

    public var description: String { "PortalAppIDRecord(<redacted>)" }
    public var debugDescription: String { description }
}

/// One allowlisted record replacement or revision-bound deletion.
public enum OwnerStoreMutation: Hashable, Sendable {
    case upsert(OwnerStoreRecord)
    case remove(StoreRecordKey, expectedRecordRevision: UInt64)

    public var key: StoreRecordKey {
        switch self {
        case .upsert(let record): record.key
        case .remove(let key, _): key
        }
    }

    public var owner: StoreOwner { key.owner }

    fileprivate var hasValidExpectedRevision: Bool {
        if case .remove(_, let revision) = self { return revision > 0 }
        return true
    }
}

/// Owner-scoped atomic change set. Business policy remains with the owner; M17 validates bindings and persists it.
public struct OwnerMutationPlan: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumMutations = 512

    public let id: UUID
    public let owner: StoreOwner
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let deadline: MonotonicDeadline
    public let mutations: [OwnerStoreMutation]

    public init(
        id: UUID,
        owner: StoreOwner,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        deadline: MonotonicDeadline,
        mutations: [OwnerStoreMutation]
    ) throws {
        guard !mutations.isEmpty,
              mutations.count <= Self.maximumMutations,
              Set(mutations.map(\.key)).count == mutations.count,
              mutations.allSatisfy({
                  $0.owner == owner
                      && $0.hasValidExpectedRevision
              }) else {
            throw PersistenceContractFailure.invalid(operation, scope: scope)
        }
        for mutation in mutations {
            if case .upsert(let record) = mutation {
                try record.validate(owner: owner, operation: operation, scope: scope, generations: generations)
            }
        }
        self.id = id
        self.owner = owner
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.deadline = deadline
        self.mutations = mutations
    }

    public func validate(expectedRevision: StoreRevision, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw PersistenceContractFailure.cancelled(operation, scope: scope) }
        guard !deadline.isExpired(at: now) else { throw PersistenceContractFailure.expired(operation, scope: scope) }
        guard expectedRevision.scope == scope,
              expectedRevision.generations == generations else {
            throw PersistenceContractFailure.stale(operation, scope: scope)
        }
    }

    public var description: String { "OwnerMutationPlan(<redacted>)" }
    public var debugDescription: String { description }
}

/// A transfer visibility request contains only M03/M04/M06 owner approvals and protected receipts.
/// The references are staged before this request; this value does not authorize external account effects.
public struct TransferPromotion: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let destinationScope: Scope
    public let destinationGenerations: ContextGenerations
    /// Store CAS revision frozen when the owner approvals were gathered.
    public let expectedStoreRevision: StoreRevision
    public let source: AccountTransferPublicationSource
    public let account: OwnerApprovedAccountBatch
    public let provider: OwnerApprovedProviderBatch?
    public let identity: OwnerApprovedIdentityBatch?
    public let requiredVaultReceipts: [VaultReceipt]
    public let requiredFileReferences: [ProtectedFileReference]
    public let requiredFileReceipts: [FileReceipt]

    /// Stable one-use transfer identity. This is distinct from operation and attempt identity.
    public var transferID: UUID { source.transferID }

    /// An authenticated team destination retains the original account-wide M04 storage lane.
    @_spi(AccountTransfer)
    public var usesAccountScopedProviderWrite: Bool {
        source.pendingReference != nil && destinationScope.teamID != nil
            && provider?.destinationState.protectedGenerations == ContextGenerations(account: destinationGenerations.account)
    }

    public init(
        operation: OperationIdentity,
        destinationScope: Scope,
        destinationGenerations: ContextGenerations,
        expectedStoreRevision: StoreRevision,
        protectedInput: ProtectedTransferInput,
        account: OwnerApprovedAccountBatch,
        provider: OwnerApprovedProviderBatch,
        identity: OwnerApprovedIdentityBatch,
        requiredVaultReceipts: [VaultReceipt],
        requiredFileReferences: [ProtectedFileReference] = [],
        requiredFileReceipts: [FileReceipt] = []
    ) throws {
        try self.init(
            operation: operation, destinationScope: destinationScope, destinationGenerations: destinationGenerations,
            expectedStoreRevision: expectedStoreRevision, source: .input(protectedInput), account: account,
            provider: provider, identity: identity, requiredVaultReceipts: requiredVaultReceipts,
            requiredFileReferences: requiredFileReferences, requiredFileReceipts: requiredFileReceipts
        )
    }

    public init(
        operation: OperationIdentity,
        destinationScope: Scope,
        destinationGenerations: ContextGenerations,
        expectedStoreRevision: StoreRevision,
        source: AccountTransferPublicationSource,
        account: OwnerApprovedAccountBatch,
        provider: OwnerApprovedProviderBatch?,
        identity: OwnerApprovedIdentityBatch?,
        requiredVaultReceipts: [VaultReceipt],
        requiredFileReferences: [ProtectedFileReference] = [],
        requiredFileReceipts: [FileReceipt] = []
    ) throws {
        guard destinationScope.accountID != nil,
              source.pendingReference != nil || (provider != nil && identity != nil) else {
            throw PersistenceContractFailure.invalid(operation, scope: destinationScope)
        }
        guard expectedStoreRevision.scope == destinationScope,
              expectedStoreRevision.generations == destinationGenerations,
              account.operation == operation,
              account.scope.scope == destinationScope,
              Self.accountApprovalGenerationsMatchDestination(
                  account.scope.generations,
                  destinationGenerations
              ),
              account.pendingImport == source.pendingReference,
              requiredFileReferences.allSatisfy({
                  $0.operation == operation
                      && (($0.scope == destinationScope && $0.generations == destinationGenerations)
                          || (source.pendingReference != nil && $0.owner == .anisette
                              && $0.scope == (try? provider?.destinationScope.protectedStorageScope())
                              && $0.generations == provider?.destinationState.protectedGenerations))
              }),
              requiredVaultReceipts.count <= 32,
              requiredFileReferences.count <= 32,
              requiredFileReceipts.count <= 32 else {
            throw PersistenceContractFailure.stale(operation, scope: destinationScope)
        }
        try Self.validateAssociations(provider: provider, identity: identity, operation: operation,
            scope: destinationScope, generations: destinationGenerations,
            signingGenerations: source.pendingReference == nil ? account.scope.generations : destinationGenerations,
            isPendingImport: source.pendingReference != nil)

        self.operation = operation
        self.destinationScope = destinationScope
        self.destinationGenerations = destinationGenerations
        self.expectedStoreRevision = expectedStoreRevision
        self.source = source
        self.account = account
        self.provider = provider
        self.identity = identity
        self.requiredVaultReceipts = requiredVaultReceipts
        self.requiredFileReferences = requiredFileReferences
        self.requiredFileReceipts = requiredFileReceipts
    }

    public func validate(at now: MonotonicInstant) throws {
        if Task.isCancelled { throw PersistenceContractFailure.cancelled(operation, scope: destinationScope) }
        guard expectedStoreRevision.scope == destinationScope,
              expectedStoreRevision.generations == destinationGenerations else {
            throw PersistenceContractFailure.stale(operation, scope: destinationScope)
        }
        switch source {
        case .input(let protectedInput):
            try protectedInput.validate(operation: operation, scope: destinationScope,
                                        generations: account.scope.generations, at: now)
        case .pending(let reference, let deadline):
            guard !deadline.isExpired(at: now) else {
                throw PersistenceContractFailure.expired(operation, scope: destinationScope)
            }
            guard reference.operation == operation, reference.matchesDestination(account.scope),
                  reference.candidateID == account.candidateID,
                  reference.candidateRevision == account.candidateRevision,
                  account.account.verifiedIdentity != nil, account.account.status == .verified else {
                throw PersistenceContractFailure.stale(operation, scope: destinationScope)
            }
        }
        try account.validate(at: now)
        try provider?.validate(at: now)
        try identity?.validate(at: now)
        guard account.operation == operation,
              account.scope.scope == destinationScope,
              Self.accountApprovalGenerationsMatchDestination(
                  account.scope.generations,
                  destinationGenerations
              ),
              account.pendingImport == source.pendingReference else {
            throw PersistenceContractFailure.stale(operation, scope: destinationScope)
        }
        try Self.validateAssociations(provider: provider, identity: identity, operation: operation,
            scope: destinationScope, generations: destinationGenerations,
            signingGenerations: source.pendingReference == nil ? account.scope.generations : destinationGenerations,
            isPendingImport: source.pendingReference != nil)

        let requiredReferences = Set([
            account.stagedMaterial, account.account.credentialReference, identity?.stagedKey,
            identity?.stagedCertificateMaterial, provider?.destinationState.adiIdentifierReference,
            provider?.destinationState.adiBlobReference
        ].compactMap { $0 })
        guard requiredReferences.count <= 32 else {
            throw PersistenceContractFailure.make(.invalidInput, operation: operation, scope: destinationScope)
        }

        var storedReferences = Set<SecretRef>()
        for receipt in requiredVaultReceipts {
            guard receipt.operation == operation,
                  receipt.certainty == .confirmed,
                  case .stored(let reference) = receipt.outcome,
                  requiredReferences.contains(reference),
                  receipt.owner == reference.owner,
                  receipt.scope == reference.scope,
                  receipt.generations == reference.generations,
                  storedReferences.insert(reference).inserted else {
                throw PersistenceContractFailure.make(.invariantViolation, operation: operation, scope: destinationScope, phase: .committing)
            }
        }
        guard storedReferences == requiredReferences else {
            throw PersistenceContractFailure.make(.invariantViolation, operation: operation, scope: destinationScope)
        }

        let requiredFiles = Set(requiredFileReferences)
        guard requiredFiles.count == requiredFileReferences.count else {
            throw PersistenceContractFailure.make(.invalidInput, operation: operation, scope: destinationScope)
        }
        var promotedFiles = Set<ProtectedFileReference>()
        for receipt in requiredFileReceipts {
            guard receipt.operation == operation,
                  receipt.certainty == .confirmed,
                  case .promoted(let reference) = receipt.outcome,
                  requiredFiles.contains(reference),
                  receipt.rootID == reference.rootID,
                  receipt.owner == reference.owner,
                  receipt.scope == reference.scope,
                  receipt.generations == reference.generations,
                  promotedFiles.insert(reference).inserted else {
                throw PersistenceContractFailure.make(.invariantViolation, operation: operation, scope: destinationScope, phase: .committing)
            }
        }
        guard promotedFiles == requiredFiles else {
            throw PersistenceContractFailure.make(.invariantViolation, operation: operation, scope: destinationScope, phase: .committing)
        }
    }

    private static func validateAssociations(
        provider: OwnerApprovedProviderBatch?, identity: OwnerApprovedIdentityBatch?,
        operation: OperationIdentity, scope: Scope, generations: ContextGenerations,
        signingGenerations: ContextGenerations, isPendingImport: Bool
    ) throws {
        guard let accountID = scope.accountID else { throw PersistenceContractFailure.invalid(operation, scope: scope) }
        if let provider {
            let accountScoped = isPendingImport && provider.destinationState.protectedGenerations == ContextGenerations(account: generations.account)
            guard provider.operation == operation, provider.destinationScope.installationID == scope.installationID,
                  provider.destinationScope.owner == .account(accountID),
                  provider.destinationState.scope == provider.destinationScope,
                  provider.destinationState.protectedGenerations == generations || accountScoped else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        }
        if let identity {
            guard identity.operation == operation, identity.scope == scope, identity.generations == signingGenerations,
                  identity.destinationReport.scope == scope, identity.destinationReport.generations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        }
    }

    /// M03 approves the transfer under its live session, but M17's durable destination records
    /// must use owner generations that survive that session. All other context generations must
    /// match exactly; the operation/attempt binding carries the temporary M03 approval context.
    private static func accountApprovalGenerationsMatchDestination(
        _ approval: ContextGenerations,
        _ destination: ContextGenerations
    ) -> Bool {
        destination.session == nil
            && approval.account == destination.account
            && approval.team == destination.team
            && approval.device == destination.device
            && approval.pairing == destination.pairing
    }

    public var description: String { "TransferPromotion(<redacted>)" }
    public var debugDescription: String { description }
}

/// The closed top-level storage write vocabulary. Transfer promotion cannot be mixed with ordinary owner changes.
public enum OwnerMutationBatch: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case ownerChanges(OwnerMutationPlan)
    case transfer(TransferPromotion)

    public var operation: OperationIdentity {
        switch self {
        case .ownerChanges(let plan): plan.operation
        case .transfer(let promotion): promotion.operation
        }
    }

    public var scope: Scope {
        switch self {
        case .ownerChanges(let plan): plan.scope
        case .transfer(let promotion): promotion.destinationScope
        }
    }

    public var generations: ContextGenerations {
        switch self {
        case .ownerChanges(let plan): plan.generations
        case .transfer(let promotion): promotion.destinationGenerations
        }
    }

    /// Stable idempotency identity for one submitted batch.
    public var batchID: UUID {
        switch self {
        case .ownerChanges(let plan): plan.id
        case .transfer(let promotion): promotion.transferID
        }
    }

    public func validate(expectedRevision: StoreRevision, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw PersistenceContractFailure.cancelled(operation, scope: scope) }
        guard expectedRevision.scope == scope, expectedRevision.generations == generations else {
            throw PersistenceContractFailure.stale(operation, scope: scope)
        }
        switch self {
        case .ownerChanges(let plan): try plan.validate(expectedRevision: expectedRevision, at: now)
        case .transfer(let promotion):
            guard promotion.expectedStoreRevision == expectedRevision else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
            try promotion.validate(at: now)
        }
    }

    public var description: String { "OwnerMutationBatch(<redacted>)" }
    public var debugDescription: String { description }
}

public enum CommitDisposition: Hashable, Sendable {
    case committed
    case unknown(Failure)
}

/// Compare-and-swap receipt. Unknown outcome is explicit and never represented as a committed revision.
public struct CommitReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let batchID: UUID
    public let expectedRevision: StoreRevision
    public let resultingRevision: StoreRevision?
    public let disposition: CommitDisposition

    public init(
        batch: OwnerMutationBatch,
        expectedRevision: StoreRevision,
        resultingRevision: StoreRevision?,
        disposition: CommitDisposition
    ) throws {
        guard expectedRevision.scope == batch.scope,
              expectedRevision.generations == batch.generations else {
            throw PersistenceContractFailure.stale(batch.operation, scope: batch.scope)
        }
        switch disposition {
        case .committed:
            guard let resultingRevision,
                  resultingRevision == (try expectedRevision.successor()) else {
                throw PersistenceContractFailure.make(.invariantViolation, scope: expectedRevision.scope, phase: .committing)
            }
        case .unknown(let failure):
            guard failure.code == .unknownOutcome,
                  failure.effectCertainty == .unknown,
                  failure.operationID == nil || failure.operationID == batch.operation.operationID,
                  failure.attemptID == nil || failure.attemptID == batch.operation.attemptID,
                  failure.scope == nil || failure.scope == batch.scope,
                  resultingRevision == nil else {
                throw PersistenceContractFailure.make(.invariantViolation, operation: batch.operation, scope: expectedRevision.scope, phase: .committing)
            }
        }
        batchID = batch.batchID
        self.expectedRevision = expectedRevision
        self.resultingRevision = resultingRevision
        self.disposition = disposition
    }

    public var certainty: EffectCertainty {
        switch disposition {
        case .committed: .confirmed
        case .unknown: .unknown
        }
    }

    public var description: String { "CommitReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

/// The owner of account/device generations can serialize a durable mutation with the same
/// authority that advances those generations. A preflight read or a second asynchronous probe is
/// not a transaction-time fence; production composition must route both operations here.
public protocol ConfigurationGenerationFence: Sendable {
    func currentGenerations(for scope: Scope) async throws -> ContextGenerations

    func withExclusiveMutation(
        scope: Scope,
        expected: ContextGenerations,
        operation: OperationIdentity,
        deadline: MonotonicDeadline,
        body: @escaping @Sendable () async throws -> CommitReceipt
    ) async throws -> CommitReceipt
}

/// Capabilities that may be granted for one protected vault operation.
public enum VaultAction: String, CaseIterable, Hashable, Sendable {
    case store
    case borrow
    case release
    case remove
    case export
    case consumeTransferInput
}

/// Exact owner, operation, scope, generation, action, purpose, and lifetime of a vault request.
public struct VaultScope: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let owner: ProtectedValueOwner
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let allowedActions: Set<VaultAction>
    public let allowedPurposes: Set<ProtectedValuePurpose>
    public let deadline: MonotonicDeadline

    public init(
        owner: ProtectedValueOwner,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        allowedActions: Set<VaultAction>,
        allowedPurposes: Set<ProtectedValuePurpose>,
        deadline: MonotonicDeadline
    ) throws {
        guard !allowedActions.isEmpty, !allowedPurposes.isEmpty,
              Self.generationsFit(generations, scope: scope) else {
            throw PersistenceContractFailure.invalid(operation, scope: scope)
        }
        self.owner = owner
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.allowedActions = allowedActions
        self.allowedPurposes = allowedPurposes
        self.deadline = deadline
    }

    fileprivate func validate(
        action: VaultAction,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        purpose: ProtectedValuePurpose?,
        at now: MonotonicInstant
    ) throws {
        if Task.isCancelled { throw PersistenceContractFailure.cancelled(self.operation, scope: self.scope) }
        guard !deadline.isExpired(at: now) else { throw PersistenceContractFailure.expired(self.operation, scope: self.scope) }
        guard allowedActions.contains(action), purpose.map(allowedPurposes.contains) ?? true else {
            throw PersistenceContractFailure.make(.userRejected, operation: self.operation, scope: self.scope)
        }
        guard self.operation == operation, self.scope == scope, self.generations == generations else {
            throw PersistenceContractFailure.stale(self.operation, scope: self.scope)
        }
    }

    private static func generationsFit(_ generations: ContextGenerations, scope: Scope) -> Bool {
        (generations.account == nil || scope.accountID != nil)
            && (generations.session == nil || scope.accountID != nil)
            && (generations.team == nil || (scope.accountID != nil && scope.teamID != nil))
            && (generations.device == nil || scope.deviceID != nil)
            && (generations.pairing == nil || scope.deviceID != nil)
    }

    public var description: String { "VaultScope(<redacted>)" }
    public var debugDescription: String { description }
}

/// Opaque bounded borrow lease. It contains no key bytes, platform handle, or file descriptor.
public struct VaultBorrowLease: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let reference: SecretRef
    public let borrower: ProtectedValueOwner
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let deadline: MonotonicDeadline

    public init(
        id: UUID,
        reference: SecretRef,
        borrower: ProtectedValueOwner,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        deadline: MonotonicDeadline,
        issuedAt now: MonotonicInstant
    ) throws {
        guard !deadline.isExpired(at: now),
              reference.scope == scope,
              reference.generations == generations,
              reference.owner == borrower else {
            throw PersistenceContractFailure.stale(operation, scope: scope)
        }
        self.id = id
        self.reference = reference
        self.borrower = borrower
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.deadline = deadline
    }

    public var description: String { "VaultBorrowLease(<redacted>)" }
    public var debugDescription: String { description }
}

/// Typed vault requests reuse M17 protected values and never carry secret bytes.
public enum VaultCommand: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case store(SecretInput, protectionClass: SecretProtectionClass)
    case borrow(SecretRef, operation: OperationIdentity, leaseDeadline: MonotonicDeadline)
    case release(VaultBorrowLease)
    case remove(SecretRef, operation: OperationIdentity)
    case export(ExportLease)
    case consumeTransferInput(ProtectedTransferInput)

    public var action: VaultAction {
        switch self {
        case .store: .store
        case .borrow: .borrow
        case .release: .release
        case .remove: .remove
        case .export: .export
        case .consumeTransferInput: .consumeTransferInput
        }
    }

    public func validate(authorization: VaultScope, at now: MonotonicInstant) throws {
        let purpose: ProtectedValuePurpose?
        switch self {
        case .store(let input, _):
            purpose = input.purpose
            try authorization.validate(action: action, operation: input.operation, scope: input.scope, generations: input.generations, purpose: purpose, at: now)
            guard input.deadline.instant <= authorization.deadline.instant else {
                throw PersistenceContractFailure.expired(input.operation, scope: input.scope)
            }
            guard input.intendedConsumer == authorization.owner else {
                throw PersistenceContractFailure.make(.userRejected, operation: input.operation, scope: input.scope)
            }
            try input.validate(
                issuer: input.issuer,
                consumer: authorization.owner,
                purpose: input.purpose,
                operation: authorization.operation,
                scope: authorization.scope,
                generations: authorization.generations,
                at: now
            )
        case .borrow(let reference, let operation, let leaseDeadline):
            purpose = reference.purpose
            try authorization.validate(action: action, operation: operation, scope: reference.scope, generations: reference.generations, purpose: purpose, at: now)
            try reference.validate(
                owner: authorization.owner,
                purpose: reference.purpose,
                scope: authorization.scope,
                generations: authorization.generations,
                protectionClass: reference.protectionClass
            )
            if leaseDeadline.isExpired(at: now) || leaseDeadline.instant > authorization.deadline.instant {
                throw PersistenceContractFailure.expired(authorization.operation, scope: authorization.scope)
            }
        case .remove(let reference, let operation):
            purpose = reference.purpose
            try authorization.validate(action: action, operation: operation, scope: reference.scope, generations: reference.generations, purpose: purpose, at: now)
            try reference.validate(
                owner: authorization.owner,
                purpose: reference.purpose,
                scope: authorization.scope,
                generations: authorization.generations,
                protectionClass: reference.protectionClass
            )
        case .release(let lease):
            purpose = lease.reference.purpose
            try authorization.validate(action: action, operation: lease.operation, scope: lease.scope, generations: lease.generations, purpose: purpose, at: now)
            // The lease deadline limits use of the borrowed value, not cleanup. A fresh,
            // unexpired authorization still bounds release of an expired lease.
            guard lease.borrower == authorization.owner,
                  lease.reference.owner == authorization.owner else {
                throw PersistenceContractFailure.stale(lease.operation, scope: lease.scope)
            }
        case .export(let lease):
            purpose = lease.purpose
            try authorization.validate(action: action, operation: lease.operation, scope: lease.scope, generations: lease.generations, purpose: purpose, at: now)
            guard lease.owner == authorization.owner,
                  !lease.deadline.isExpired(at: now),
                  lease.deadline.instant <= authorization.deadline.instant else {
                throw PersistenceContractFailure.stale(lease.operation, scope: lease.scope)
            }
        case .consumeTransferInput(let input):
            purpose = .accountTransfer
            try authorization.validate(action: action, operation: input.operation, scope: input.scope, generations: input.generations, purpose: purpose, at: now)
            guard authorization.owner == .accountTransfer else {
                throw PersistenceContractFailure.make(.userRejected, operation: input.operation, scope: input.scope)
            }
            guard input.deadline.instant <= authorization.deadline.instant else {
                throw PersistenceContractFailure.expired(input.operation, scope: input.scope)
            }
            try input.validate(operation: authorization.operation, scope: authorization.scope, generations: authorization.generations, at: now)
        }
    }

    public var operation: OperationIdentity {
        switch self {
        case .store(let input, _): input.operation
        case .borrow(_, let operation, _), .remove(_, let operation): operation
        case .release(let lease): lease.operation
        case .export(let lease): lease.operation
        case .consumeTransferInput(let input): input.operation
        }
    }

    public var description: String { "VaultCommand(<redacted>)" }
    public var debugDescription: String { description }
}

/// A vault result is either a bounded opaque reference/lease or an explicit partial/unknown outcome.
public struct VaultReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Outcome: Hashable, Sendable {
        case stored(SecretRef)
        case borrowed(VaultBorrowLease)
        case released(SecretRef)
        case removed(SecretRef)
        case exported(ExportLease)
        case transferInputConsumed
        case partial(Failure)
        case unknown(Failure)
    }

    public let operation: OperationIdentity
    public let owner: ProtectedValueOwner
    public let scope: Scope
    public let generations: ContextGenerations
    public let outcome: Outcome

    public init(command: VaultCommand, owner: ProtectedValueOwner, outcome: Outcome) throws {
        let operation: OperationIdentity
        let scope: Scope
        let generations: ContextGenerations
        let expectedOwner: ProtectedValueOwner
        switch command {
        case .store(let input, _):
            operation = input.operation; scope = input.scope; generations = input.generations
            expectedOwner = input.intendedConsumer
        case .borrow(let reference, let boundOperation, _), .remove(let reference, let boundOperation):
            operation = boundOperation; scope = reference.scope; generations = reference.generations
            expectedOwner = reference.owner
        case .release(let lease):
            operation = lease.operation; scope = lease.scope; generations = lease.generations
            expectedOwner = lease.borrower
        case .export(let lease):
            operation = lease.operation; scope = lease.scope; generations = lease.generations
            expectedOwner = lease.owner
        case .consumeTransferInput(let input):
            operation = input.operation; scope = input.scope; generations = input.generations
            expectedOwner = .accountTransfer
        }
        guard owner == expectedOwner else {
            throw PersistenceContractFailure.make(.userRejected, operation: operation, scope: scope)
        }
        let outcomeMatchesCommand: Bool
        switch (command, outcome) {
        case (.store, .stored), (.borrow, .borrowed), (.release, .released),
             (.remove, .removed), (.export, .exported), (.consumeTransferInput, .transferInputConsumed),
             (_, .partial), (_, .unknown):
            outcomeMatchesCommand = true
        default:
            outcomeMatchesCommand = false
        }
        guard outcomeMatchesCommand else {
            throw PersistenceContractFailure.make(.invariantViolation, operation: operation, scope: scope, phase: .committing)
        }
        switch outcome {
        case .stored(let reference):
            guard reference.owner == owner, reference.scope == scope, reference.generations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
            guard case .store(let input, let protectionClass) = command,
                  reference.purpose == input.purpose,
                  reference.protectionClass == protectionClass else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
        case .released(let reference):
            guard case .release(let lease) = command, reference == lease.reference else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .removed(let reference):
            guard case .remove(let requested, _) = command, reference == requested else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .borrowed(let lease):
            guard case .borrow(let reference, _, let requestedDeadline) = command,
                  lease.reference == reference,
                  lease.borrower == owner,
                  lease.operation == operation,
                  lease.scope == scope,
                  lease.generations == generations,
                  lease.deadline.instant <= requestedDeadline.instant else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .exported(let lease):
            guard case .export(let requestedLease) = command, lease == requestedLease else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
        case .transferInputConsumed:
            guard case .consumeTransferInput = command else {
                throw PersistenceContractFailure.make(.invariantViolation, operation: operation, scope: scope)
            }
        case .partial(let failure):
            guard failure.effectCertainty == .partial,
                  failure.operationID == nil || failure.operationID == operation.operationID,
                  failure.attemptID == nil || failure.attemptID == operation.attemptID,
                  failure.scope == nil || failure.scope == scope else {
                throw PersistenceContractFailure.make(.invariantViolation, operation: operation, scope: scope)
            }
        case .unknown(let failure):
            guard failure.code == .unknownOutcome, failure.effectCertainty == .unknown,
                  failure.operationID == nil || failure.operationID == operation.operationID,
                  failure.attemptID == nil || failure.attemptID == operation.attemptID,
                  failure.scope == nil || failure.scope == scope else {
                throw PersistenceContractFailure.make(.invariantViolation, operation: operation, scope: scope)
            }
        }
        self.operation = operation
        self.owner = owner
        self.scope = scope
        self.generations = generations
        self.outcome = outcome
    }

    public var certainty: EffectCertainty {
        switch outcome {
        case .partial: .partial
        case .unknown: .unknown
        default: .confirmed
        }
    }

    public var storedReference: SecretRef? {
        guard case .stored(let reference) = outcome else { return nil }
        return reference
    }

    public var description: String { "VaultReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

/// Opaque identity of one private protected file. No path, descriptor, or file bytes cross Domain.
public struct ProtectedFileReference: Hashable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let rootID: UUID
    public let owner: ProtectedValueOwner
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let digest: SHA256Digest
    public let byteCount: UInt64
    public let revision: UInt64

    public init(
        id: UUID,
        rootID: UUID,
        owner: ProtectedValueOwner,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        digest: SHA256Digest,
        byteCount: UInt64,
        revision: UInt64
    ) throws {
        guard byteCount > 0, revision > 0 else {
            throw PersistenceContractFailure.invalid(operation, scope: scope)
        }
        self.id = id
        self.rootID = rootID
        self.owner = owner
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.digest = digest
        self.byteCount = byteCount
        self.revision = revision
    }

    public var description: String { "ProtectedFileReference(<redacted>)" }
    public var debugDescription: String { description }
}

/// In-memory source handle for protected-file staging; no source path or raw data is accepted.
public enum ProtectedFileSource: Hashable, Sendable {
    case artifact(ArtifactRef)
    case backup(BackupContentReference)
    case transfer(ProtectedTransferInput)
    case existing(ProtectedFileReference)
    /// M06 supplies an encrypted identity container directly to the existing protected-file
    /// adapter. The ordinary file-command path cannot resolve this source.
    case identityExport
    case providerRegistryImport
    case providerRegistryExport
    case anisetteHeaderExport
    case databaseImageExport

    /// Direct bounded owner stages cannot be resolved through the generic file command.
    @_spi(ProtectedOwnerStaging) public var directStageOwner: ProtectedValueOwner? {
        switch self {
        case .identityExport: .identities
        case .providerRegistryImport: .artifacts
        case .providerRegistryExport, .anisetteHeaderExport: .anisette
        case .databaseImageExport: .diagnostics
        default: nil
        }
    }
}

public struct ProtectedFileStage: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let source: ProtectedFileSource
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let digest: SHA256Digest
    public let byteCount: UInt64
    public let deadline: MonotonicDeadline

    public init(
        id: UUID,
        source: ProtectedFileSource,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        digest: SHA256Digest,
        byteCount: UInt64,
        deadline: MonotonicDeadline
    ) throws {
        guard byteCount > 0 else { throw PersistenceContractFailure.invalid(operation, scope: scope) }
        switch source {
        case .identityExport:
            guard byteCount <= 8 * 1024 * 1024 else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
        case .providerRegistryImport, .providerRegistryExport:
            let overhead: UInt64 = source == .providerRegistryExport ? 128 : 0
            guard byteCount <= ConfigurationArtifactReadRequest.maximumCandidateBytes + overhead else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
        case .anisetteHeaderExport:
            guard byteCount <= UInt64(AnisetteHeaderSettings.maximumJSONBytes) + 128 else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
        case .databaseImageExport:
            guard byteCount <= DiagnosticExport.maximumByteCount else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
        case .artifact(let artifact):
            guard artifact.byteCount == byteCount, artifact.id.digest.digest == digest else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
        case .backup(let content):
            guard content.byteCount == byteCount, content.digest == digest else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
        case .transfer(let input):
            guard input.operation == operation, input.scope == scope, input.generations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
            guard deadline.instant <= input.deadline.instant else {
                throw PersistenceContractFailure.expired(operation, scope: scope)
            }
        case .existing(let file):
            guard file.operation == operation, file.scope == scope, file.generations == generations else {
                throw PersistenceContractFailure.stale(operation, scope: scope)
            }
            guard file.digest == digest, file.byteCount == byteCount else {
                throw PersistenceContractFailure.invalid(operation, scope: scope)
            }
        }
        self.id = id
        self.source = source
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.digest = digest
        self.byteCount = byteCount
        self.deadline = deadline
    }

    public var description: String { "ProtectedFileStage(<redacted>)" }
    public var debugDescription: String { description }
}

/// A read lease exposes bounded identity/lifetime metadata only. The adapter owns actual descriptors and draining.
public struct ProtectedFileReadLease: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let file: ProtectedFileReference
    public let deadline: MonotonicDeadline

    public init(id: UUID, file: ProtectedFileReference, deadline: MonotonicDeadline, issuedAt now: MonotonicInstant) throws {
        guard !deadline.isExpired(at: now) else {
            throw PersistenceContractFailure.expired(file.operation, scope: file.scope)
        }
        self.id = id
        self.file = file
        self.deadline = deadline
    }

    public var description: String { "ProtectedFileReadLease(<redacted>)" }
    public var debugDescription: String { description }
}

/// Typed protected-file operations. The exact root and action set come from the reused FileScope.
public enum ProtectedFileCommand: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case stage(ProtectedFileStage)
    case promote(ProtectedFileReference, expectedRevision: UInt64)
    case read(ProtectedFileReference, leaseDeadline: MonotonicDeadline)
    case remove(ProtectedFileReference, expectedRevision: UInt64)
    case cleanupStage(ProtectedFileReference, expectedRevision: UInt64)
    /// P18 cleanup is a new operation attempt against an immutable file identity. The
    /// reference keeps its creation operation; `attempt` binds the destructive dispatch to
    /// the independently approved cleanup attempt.
    case cleanup(ProtectedFileReference, attempt: OperationIdentity, expectedRevision: UInt64)

    public var operation: OperationIdentity {
        switch self {
        case .stage(let value): value.operation
        case .promote(let value, _), .read(let value, _), .remove(let value, _), .cleanupStage(let value, _): value.operation
        case .cleanup(_, let attempt, _): attempt
        }
    }

    public var scope: Scope {
        switch self {
        case .stage(let value): value.scope
        case .promote(let value, _), .read(let value, _), .remove(let value, _), .cleanupStage(let value, _): value.scope
        case .cleanup(let value, _, _): value.scope
        }
    }

    public var generations: ContextGenerations {
        switch self {
        case .stage(let value): value.generations
        case .promote(let value, _), .read(let value, _), .remove(let value, _), .cleanupStage(let value, _): value.generations
        case .cleanup(let value, _, _): value.generations
        }
    }

    public func validate(authorization: FileScope, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw PersistenceContractFailure.cancelled(operation, scope: scope) }
        let action: FileAction
        let owner: ProtectedValueOwner
        let rootID: UUID
        let revision: UInt64?
        switch self {
        case .stage(let stage):
            action = .write; owner = authorization.owner; rootID = authorization.rootID; revision = nil
            guard !stage.deadline.isExpired(at: now),
                  stage.deadline.instant <= authorization.deadline.instant else {
                throw PersistenceContractFailure.expired(stage.operation, scope: stage.scope)
            }
            if case .transfer(let input) = stage.source {
                try input.validate(operation: stage.operation, scope: stage.scope, generations: stage.generations, at: now)
            }
            if case .existing(let file) = stage.source {
                guard file.rootID == authorization.rootID, file.owner == authorization.owner else {
                    throw PersistenceContractFailure.make(.userRejected, operation: stage.operation, scope: stage.scope)
                }
            }
        case .promote(let file, let expected):
            action = .rename; owner = file.owner; rootID = file.rootID; revision = expected
            guard file.revision == expected else {
                throw PersistenceContractFailure.stale(file.operation, scope: file.scope)
            }
        case .read(let file, let deadline):
            action = .read; owner = file.owner; rootID = file.rootID; revision = nil
            guard !deadline.isExpired(at: now), deadline.instant <= authorization.deadline.instant else {
                throw PersistenceContractFailure.expired(file.operation, scope: file.scope)
            }
        case .remove(let file, let expected):
            action = .delete; owner = file.owner; rootID = file.rootID; revision = expected
            guard file.revision == expected else {
                throw PersistenceContractFailure.stale(file.operation, scope: file.scope)
            }
        case .cleanupStage(let file, let expected):
            action = .delete; owner = file.owner; rootID = file.rootID; revision = expected
            guard file.revision == expected else {
                throw PersistenceContractFailure.stale(file.operation, scope: file.scope)
            }
        case .cleanup(let file, let attempt, let expected):
            action = .delete; owner = file.owner; rootID = file.rootID; revision = expected
            guard file.revision == expected,
                  attempt != file.operation,
                  attempt.operationID != file.operation.operationID,
                  attempt.parentOperationID == nil,
                  attempt.requestID != nil else {
                throw PersistenceContractFailure.invalid(attempt, scope: file.scope)
            }
        }
        try authorization.validate(
            action: action,
            owner: owner,
            operation: operation,
            scope: scope,
            generations: generations,
            at: now
        )
        guard rootID == authorization.rootID else {
            throw PersistenceContractFailure.make(.userRejected, operation: operation, scope: scope)
        }
        if let revision, revision == 0 {
            throw PersistenceContractFailure.invalid(operation, scope: scope)
        }
    }

    public var description: String { "ProtectedFileCommand(<redacted>)" }
    public var debugDescription: String { description }
}

public struct FileReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Outcome: Hashable, Sendable {
        case staged(ProtectedFileReference)
        case promoted(ProtectedFileReference)
        case readLease(ProtectedFileReadLease)
        case removed(ProtectedFileReference)
        case cleaned(ProtectedFileReference)
        case partial(Failure)
        case unknown(Failure)
    }

    public let operation: OperationIdentity
    public let rootID: UUID
    public let owner: ProtectedValueOwner
    public let scope: Scope
    public let generations: ContextGenerations
    public let outcome: Outcome

    public init(command: ProtectedFileCommand, authorization: FileScope, outcome: Outcome, at now: MonotonicInstant) throws {
        try command.validate(authorization: authorization, at: now)
        let outcomeMatchesCommand: Bool
        switch (command, outcome) {
        case (.stage, .staged), (.promote, .promoted), (.read, .readLease), (.remove, .removed), (.cleanupStage, .cleaned),
             (.cleanup, .removed), (.cleanup, .cleaned),
             (_, .partial), (_, .unknown):
            outcomeMatchesCommand = true
        default:
            outcomeMatchesCommand = false
        }
        guard outcomeMatchesCommand else {
            throw PersistenceContractFailure.make(.invariantViolation, operation: command.operation, scope: command.scope, phase: .committing)
        }
        switch outcome {
        case .staged(let file):
            guard case .stage(let stage) = command,
                  file.digest == stage.digest,
                  file.byteCount == stage.byteCount,
                  file.revision > 0 else {
                throw PersistenceContractFailure.make(.invariantViolation, operation: command.operation, scope: command.scope, phase: .committing)
            }
            try Self.validateReturnedFile(file, authorization: authorization, command: command)
        case .promoted(let file):
            let (nextRevision, overflow) = Self.expectedPromotionRevision(for: command)
            guard case .promote(let requested, let expectedRevision) = command,
                  !overflow,
                  file.id == requested.id,
                  file.digest == requested.digest,
                  file.byteCount == requested.byteCount,
                  file.revision == nextRevision,
                  expectedRevision > 0 else {
                throw PersistenceContractFailure.make(.invariantViolation, operation: command.operation, scope: command.scope, phase: .committing)
            }
            try Self.validateReturnedFile(file, authorization: authorization, command: command)
        case .removed(let file), .cleaned(let file):
            let requestedFile: ProtectedFileReference
            switch command {
            case .remove(let requested, _), .cleanupStage(let requested, _), .cleanup(let requested, _, _): requestedFile = requested
            default: throw PersistenceContractFailure.make(.invariantViolation, operation: command.operation, scope: command.scope, phase: .committing)
            }
            guard file == requestedFile else {
                throw PersistenceContractFailure.stale(command.operation, scope: command.scope)
            }
            try Self.validateReturnedFile(file, authorization: authorization, command: command)
        case .readLease(let lease):
            guard case .read(let requested, _) = command,
                  lease.file == requested,
                  !lease.deadline.isExpired(at: now),
                  Self.isLeaseWithinReadCommand(lease, command: command) else {
                throw PersistenceContractFailure.stale(command.operation, scope: command.scope)
            }
            try Self.validateReturnedFile(lease.file, authorization: authorization, command: command)
        case .partial(let failure):
            guard failure.effectCertainty == .partial,
                  failure.operationID == nil || failure.operationID == command.operation.operationID,
                  failure.attemptID == nil || failure.attemptID == command.operation.attemptID,
                  failure.scope == nil || failure.scope == command.scope else {
                throw PersistenceContractFailure.make(.invariantViolation, operation: command.operation, scope: command.scope)
            }
        case .unknown(let failure):
            guard failure.code == .unknownOutcome,
                  failure.effectCertainty == .unknown,
                  failure.operationID == nil || failure.operationID == command.operation.operationID,
                  failure.attemptID == nil || failure.attemptID == command.operation.attemptID,
                  failure.scope == nil || failure.scope == command.scope else {
                throw PersistenceContractFailure.make(.invariantViolation, operation: command.operation, scope: command.scope)
            }
        }
        self.operation = command.operation
        rootID = authorization.rootID
        owner = authorization.owner
        scope = command.scope
        generations = command.generations
        self.outcome = outcome
    }

    private static func validateReturnedFile(
        _ file: ProtectedFileReference,
        authorization: FileScope,
        command: ProtectedFileCommand
    ) throws {
        // A P18 cleanup receipt is bound to the cleanup attempt, while the immutable file
        // reference must continue to carry its original creation operation.
        let expectedFileOperation: OperationIdentity
        if case .cleanup(let requested, _, _) = command {
            expectedFileOperation = requested.operation
        } else {
            expectedFileOperation = command.operation
        }
        guard file.rootID == authorization.rootID, file.owner == authorization.owner,
              file.operation == expectedFileOperation, file.scope == command.scope,
              file.generations == command.generations else {
            throw PersistenceContractFailure.stale(command.operation, scope: command.scope)
        }
    }

    private static func expectedPromotionRevision(for command: ProtectedFileCommand) -> (value: UInt64, overflow: Bool) {
        guard case .promote(_, let revision) = command else { return (0, true) }
        let (value, overflow) = revision.addingReportingOverflow(1)
        return (value, overflow)
    }

    public var certainty: EffectCertainty {
        switch outcome {
        case .partial: .partial
        case .unknown: .unknown
        default: .confirmed
        }
    }

    public var promotedReference: ProtectedFileReference? {
        guard case .promoted(let reference) = outcome else { return nil }
        return reference
    }

    private static func isLeaseWithinReadCommand(_ lease: ProtectedFileReadLease, command: ProtectedFileCommand) -> Bool {
        guard case .read(_, let requestedDeadline) = command else { return false }
        return lease.deadline.instant <= requestedDeadline.instant
    }

    public var description: String { "FileReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

/// A bounded closed journal operation over the shared operation reducer and observation envelope.
public enum JournalCommand: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case admit(plan: OperationPlan, initialSnapshot: OperationSnapshot)
    /// M17 issues one process-bound capability for a frozen M12 parent and one exact M11 child attempt.
    case authorizeBackupChild(parent: OperationIdentity, childPlan: OperationPlan, childAttemptID: AttemptID)
    /// Admission for a backup child must carry the capability issued for this exact plan and attempt.
    case admitBackupChild(plan: OperationPlan, initialSnapshot: OperationSnapshot, capability: ParentLockCapability)
    case transition(before: OperationSnapshot, event: OperationEvent, committedSnapshot: OperationSnapshot)
    case commitOutcome(event: CommittedOperationEvent, installedState: AppInstalledStateSnapshot?)
    case saveRecoveryProposal(RecoveryPlan)
    case publishOutbox(CommittedOperationEvent)
    case read(OperationID, scope: Scope, generations: ContextGenerations, after: EventSequence)

    public var operationID: OperationID {
        switch self {
        case .admit(let plan, _): plan.operationID
        case .authorizeBackupChild(let parent, _, _): parent.operationID
        case .admitBackupChild(let plan, _, _): plan.operationID
        case .transition(let before, _, _): before.operationID
        case .commitOutcome(let event, _), .publishOutbox(let event): event.operationID
        case .saveRecoveryProposal(let plan): plan.operationID
        case .read(let operationID, _, _, _): operationID
        }
    }

    public func validate(owner expectedOwner: OperationOwner, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw PersistenceContractFailure.cancelled(scope: nil) }
        switch self {
        case .admit(let plan, let initial):
            guard OperationOwner.owner(for: plan.kind) == expectedOwner else {
                throw PersistenceContractFailure.make(.userRejected, operation: OperationIdentity(operationID: plan.operationID, attemptID: initial.attemptID), scope: plan.context.scope)
            }
            guard initial.plan == plan,
                  initial.state == .created,
                  initial.revision.rawValue == 0,
                  initial.effects.isEmpty else {
                throw PersistenceContractFailure.make(.invariantViolation, operation: OperationIdentity(operationID: plan.operationID, attemptID: initial.attemptID), scope: plan.context.scope)
            }
            guard !plan.deadline.isExpired(at: now) else {
                throw PersistenceContractFailure.expired(OperationIdentity(operationID: plan.operationID, attemptID: initial.attemptID), scope: plan.context.scope)
            }
        case .authorizeBackupChild(let parent, let childPlan, let childAttemptID):
            guard expectedOwner == .backups,
                  parent.operationID != childPlan.operationID,
                  childPlan.parentOperationID == parent.operationID,
                  OperationOwner.owner(for: childPlan.kind) == .appManagement else {
                throw PersistenceContractFailure.make(.userRejected)
            }
            guard !childPlan.deadline.isExpired(at: now) else {
                throw PersistenceContractFailure.expired(OperationIdentity(operationID: childPlan.operationID, attemptID: childAttemptID), scope: childPlan.context.scope)
            }
        case .admitBackupChild(let plan, let initial, let capability):
            guard expectedOwner == .appManagement,
                  OperationOwner.owner(for: plan.kind) == .appManagement,
                  plan.parentOperationID != nil,
                  capability.isWellFormed,
                  initial.plan == plan,
                  initial.state == .created,
                  initial.revision.rawValue == 0,
                  initial.effects.isEmpty else {
                throw PersistenceContractFailure.make(.userRejected)
            }
            guard !plan.deadline.isExpired(at: now) else {
                throw PersistenceContractFailure.expired(OperationIdentity(operationID: plan.operationID, attemptID: initial.attemptID), scope: plan.context.scope)
            }
        case .transition(let before, let event, let committed):
            let envelope = try CommittedOperationEvent(before: before, event: event, committedSnapshot: committed)
            guard envelope.owner == expectedOwner else {
                throw PersistenceContractFailure.make(.userRejected, operation: OperationIdentity(operationID: before.operationID, attemptID: before.attemptID), scope: before.scope)
            }
        case .commitOutcome(let event, let installedState):
            guard event.owner == expectedOwner, event.isTerminal else {
                throw PersistenceContractFailure.make(.userRejected, scope: event.terminalSnapshot?.scope)
            }
            if let installedState,
               installedState.operationID != event.operationID
                || installedState.scope != event.terminalSnapshot?.scope
                || installedState.generations != event.generations {
                throw PersistenceContractFailure.stale(scope: event.terminalSnapshot?.scope)
            }
        case .saveRecoveryProposal(let plan):
            guard plan.owner == expectedOwner else {
                throw PersistenceContractFailure.make(.userRejected, operation: OperationIdentity(operationID: plan.operationID, attemptID: plan.attemptID), scope: plan.scope)
            }
            guard !plan.expiresAt.isExpired(at: now) else {
                throw PersistenceContractFailure.expired(OperationIdentity(operationID: plan.operationID, attemptID: plan.attemptID), scope: plan.scope)
            }
        case .publishOutbox(let event):
            guard event.owner == expectedOwner else {
                throw PersistenceContractFailure.make(.userRejected, scope: event.terminalSnapshot?.scope)
            }
        case .read:
            break
        }
    }

    public var description: String { "JournalCommand(<redacted>)" }
    public var debugDescription: String { description }
}

/// Complete resource binding state supplied with an operation-journal transaction. `unchanged`
/// preserves a previously explicit binding; it never turns an unindexed legacy row into a
/// resource-free operation. `resourceFree` is an explicit owner assertion for this attempt.
public enum JournalOperationResourceUpdate: Hashable, Sendable {
    case unchanged
    case resourceFree
    case replace([RecoveryResource])
}

/// Consumer obligations for an event created by the same journal transaction. `preserve` is
/// valid only when replaying an already-persisted outbox row; new events must be explicit.
public enum JournalEventResourceUpdate: Hashable, Sendable {
    case notApplicable
    case preserve
    case resourceFree
    case holds([RecoveryOutboxHold])
}

/// Additive M17 metadata for atomic owner-operation, journal and outbox writes. The legacy
/// journal overload remains available, but records written through it have unknown resource
/// coverage until an owner supplies a typed mapping.
public struct JournalRecoveryMetadata: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operationResources: JournalOperationResourceUpdate
    public let eventResources: JournalEventResourceUpdate

    public init(
        operationResources: JournalOperationResourceUpdate,
        eventResources: JournalEventResourceUpdate = .notApplicable
    ) throws {
        switch operationResources {
        case .replace(let resources):
            guard !resources.isEmpty, resources.count <= 128,
                  Set(resources.map(\.key)).count == resources.count else {
                throw PersistenceContractFailure.make(.invalidInput)
            }
        case .unchanged, .resourceFree:
            break
        }
        if case .holds(let holds) = eventResources {
            guard !holds.isEmpty, holds.count <= 128,
                  Set(holds.map { EventHoldKey(resource: $0.resource.key, consumer: $0.consumer) }).count == holds.count else {
                throw PersistenceContractFailure.make(.invalidInput)
            }
        }
        self.operationResources = operationResources
        self.eventResources = eventResources
    }

    @_spi(PrivateStore)
    public func validate(command: JournalCommand, owner: OperationOwner) throws {
        switch command {
        case .admit(let plan, _), .admitBackupChild(let plan, _, _):
            guard owner == OperationOwner.owner(for: plan.kind),
                  operationResources != .unchanged,
                  eventResources == .notApplicable else {
                throw PersistenceContractFailure.make(.userRejected, scope: plan.context.scope)
            }
            try validateResources(operationResources, installationID: plan.context.scope.installationID)

        case .authorizeBackupChild(_, let plan, _):
            guard operationResources == .unchanged, eventResources == .notApplicable else {
                throw PersistenceContractFailure.make(.invalidInput, scope: plan.context.scope)
            }

        case .transition(let before, let event, let committed):
            let envelope = try CommittedOperationEvent(before: before, event: event, committedSnapshot: committed)
            guard envelope.owner == owner,
                  eventResources != .notApplicable, eventResources != .preserve else {
                throw PersistenceContractFailure.make(.userRejected, scope: before.scope)
            }
            try validateResources(operationResources, installationID: before.scope.installationID)
            try validateEventResources(eventResources, event: envelope, owner: owner, scope: before.scope)

        case .commitOutcome(let event, _):
            guard event.owner == owner,
                  eventResources != .notApplicable, eventResources != .preserve,
                  let snapshot = event.terminalSnapshot else {
                throw PersistenceContractFailure.make(.userRejected, scope: event.terminalSnapshot?.scope)
            }
            try validateResources(operationResources, installationID: snapshot.scope.installationID)
            try validateEventResources(eventResources, event: event, owner: owner, scope: snapshot.scope)

        case .saveRecoveryProposal(let plan):
            guard plan.owner == owner, eventResources == .notApplicable else {
                throw PersistenceContractFailure.make(.userRejected, scope: plan.scope)
            }
            try validateResources(operationResources, installationID: plan.scope.installationID)

        case .publishOutbox(let event):
            guard event.owner == owner,
                  operationResources == .unchanged,
                  eventResources == .preserve else {
                throw PersistenceContractFailure.make(.invalidInput, scope: event.terminalSnapshot?.scope)
            }

        case .read:
            guard operationResources == .unchanged, eventResources == .notApplicable else {
                throw PersistenceContractFailure.make(.invalidInput)
            }
        }
    }

    private func validateResources(
        _ update: JournalOperationResourceUpdate,
        installationID: InstallationID
    ) throws {
        guard case .replace(let resources) = update else { return }
        guard resources.allSatisfy({ $0.key.partition.scope.installationID == installationID }) else {
            throw PersistenceContractFailure.make(.invalidInput)
        }
    }

    private func validateEventResources(
        _ update: JournalEventResourceUpdate,
        event: CommittedOperationEvent,
        owner: OperationOwner,
        scope: Scope
    ) throws {
        guard case .holds(let holds) = update else { return }
        guard holds.allSatisfy({ hold in
                  hold.owner == owner
                      && hold.operation.operationID == event.operationID
                      && hold.operation.attemptID == event.attemptID
                      && hold.scope == scope
                      && hold.generations == event.generations
                      && hold.eventRevision == event.committedRevision
                      && hold.delivery == .awaitingAcknowledgement
              }) else {
            throw PersistenceContractFailure.make(.invalidInput, scope: event.terminalSnapshot?.scope)
        }
    }

    public var description: String { "JournalRecoveryMetadata(<redacted>)" }
    public var debugDescription: String { description }
}

private struct EventHoldKey: Hashable {
    let resource: RecoveryResourceKey
    let consumer: CommittedEventConsumerID
}

/// Journal outcome receipts reference the common event/owner contracts and retain unknown outcomes.
public struct JournalReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Outcome: Hashable, Sendable {
        case admitted(OperationSnapshot)
        case backupChildCapabilityIssued(ParentLockCapability)
        /// An exact authorization is still live in this process; no new token was minted or stored.
        case backupChildAuthorizationPending
        case transitioned(CommittedOperationEvent)
        case outcomeCommitted(CommittedOperationEvent, installedState: AppInstalledStateSnapshot?)
        case recoveryStored(RecoveryPlan)
        case outboxPublished(CommittedOperationEvent)
        case snapshot(OperationSnapshot)
        case duplicate(OperationSnapshot)
        case unknown(Failure)
    }

    public let operationID: OperationID
    public let owner: OperationOwner
    public let revision: StoreRevision
    public let outcome: Outcome

    public init(command: JournalCommand, owner: OperationOwner, revision: StoreRevision, outcome: Outcome) throws {
        let matchesCommand: Bool
        switch (command, outcome) {
        case (.admit, .admitted), (.admitBackupChild, .admitted),
             (.authorizeBackupChild, .backupChildCapabilityIssued),
             (.authorizeBackupChild, .backupChildAuthorizationPending),
             (.transition, .transitioned), (.commitOutcome, .outcomeCommitted),
             (.saveRecoveryProposal, .recoveryStored), (.publishOutbox, .outboxPublished), (.read, .snapshot),
             (.admit, .duplicate), (.admitBackupChild, .duplicate), (_, .unknown):
            matchesCommand = true
        default:
            matchesCommand = false
        }
        guard matchesCommand else {
            throw PersistenceContractFailure.make(.invariantViolation, scope: nil)
        }
        let commandContext = Self.commandStoreContext(command)
        guard commandContext.map({ revision.scope == $0.scope && revision.generations == $0.generations }) ?? true else {
            throw PersistenceContractFailure.stale(scope: revision.scope)
        }
        switch outcome {
        case .admitted(let snapshot):
            let planAndInitial: (OperationPlan, OperationSnapshot)?
            switch command {
            case .admit(let plan, let initial), .admitBackupChild(let plan, let initial, _):
                planAndInitial = (plan, initial)
            default:
                planAndInitial = nil
            }
            guard let (plan, initial) = planAndInitial,
                  snapshot == initial,
                  snapshot.plan == plan,
                  snapshot.operationID == command.operationID,
                  OperationOwner.owner(for: snapshot.plan.kind) == owner else {
                throw PersistenceContractFailure.stale(OperationIdentity(operationID: snapshot.operationID, attemptID: snapshot.attemptID), scope: snapshot.scope)
            }
        case .duplicate(let snapshot):
            // A snapshot can prove admission deduplication only when it retains the exact
            // RequestID+plan identity. Transition/effect/outbox/recovery retries require their
            // event- or proposal-specific receipt; an operation ID alone is not command identity.
            let duplicatePlan: OperationPlan?
            let duplicateAttemptID: AttemptID?
            switch command {
            case .admit(let plan, _):
                duplicatePlan = plan
                duplicateAttemptID = nil
            case .admitBackupChild(let plan, let initial, _):
                duplicatePlan = plan
                duplicateAttemptID = initial.attemptID
            default:
                duplicatePlan = nil
                duplicateAttemptID = nil
            }
            guard let plan = duplicatePlan,
                  snapshot.plan == plan,
                  snapshot.operationID == command.operationID,
                  duplicateAttemptID.map({ snapshot.attemptID == $0 }) ?? true,
                  commandContext.map({ snapshot.scope == $0.scope && snapshot.generations == $0.generations }) ?? true,
                  OperationOwner.owner(for: snapshot.plan.kind) == owner else {
                throw PersistenceContractFailure.stale(OperationIdentity(operationID: snapshot.operationID, attemptID: snapshot.attemptID), scope: snapshot.scope)
            }
        case .transitioned(let event):
            guard case .transition(let before, let requestedEvent, let committedSnapshot) = command,
                  event == (try CommittedOperationEvent(before: before, event: requestedEvent, committedSnapshot: committedSnapshot)),
                  event.operationID == command.operationID,
                  event.owner == owner else {
                throw PersistenceContractFailure.stale(scope: event.terminalSnapshot?.scope)
            }
        case .outboxPublished(let event):
            guard case .publishOutbox(let requestedEvent) = command,
                  event == requestedEvent,
                  event.operationID == command.operationID,
                  event.owner == owner else {
                throw PersistenceContractFailure.stale(scope: event.terminalSnapshot?.scope)
            }
        case .outcomeCommitted(let event, let installedState):
            guard case .commitOutcome(let requestedEvent, let requestedInstalledState) = command,
                  event == requestedEvent,
                  installedState == requestedInstalledState,
                  event.operationID == command.operationID,
                  event.owner == owner,
                  event.isTerminal else {
                throw PersistenceContractFailure.stale(scope: event.terminalSnapshot?.scope)
            }
        case .recoveryStored(let plan):
            guard case .saveRecoveryProposal(let requestedPlan) = command,
                  plan == requestedPlan,
                  plan.operationID == command.operationID,
                  plan.owner == owner else {
                throw PersistenceContractFailure.stale(OperationIdentity(operationID: plan.operationID, attemptID: plan.attemptID), scope: plan.scope)
            }
        case .backupChildCapabilityIssued(let capability):
            guard case .authorizeBackupChild(_, let childPlan, _) = command,
                  owner == .backups,
                  capability.isWellFormed,
                  revision.scope == childPlan.context.scope,
                  revision.generations == childPlan.context.generations else {
                throw PersistenceContractFailure.make(.invariantViolation, phase: .committing)
            }
        case .backupChildAuthorizationPending:
            guard case .authorizeBackupChild = command, owner == .backups else {
                throw PersistenceContractFailure.make(.invariantViolation, phase: .committing)
            }
        case .snapshot(let snapshot):
            guard snapshot.operationID == command.operationID,
                  OperationOwner.owner(for: snapshot.plan.kind) == owner,
                  commandContext.map({ snapshot.scope == $0.scope && snapshot.generations == $0.generations }) ?? false else {
                throw PersistenceContractFailure.stale()
            }
        case .unknown(let failure):
            guard failure.code == .unknownOutcome,
                  failure.effectCertainty == .unknown,
                  failure.operationID == nil || failure.operationID == command.operationID,
                  failure.attemptID == nil || failure.attemptID == Self.commandAttemptID(command),
                  failure.scope == nil || (commandContext.map({ failure.scope == $0.scope }) ?? true) else {
                throw PersistenceContractFailure.make(.invariantViolation, scope: revision.scope, phase: .committing)
            }
        }
        operationID = command.operationID
        self.owner = owner
        self.revision = revision
        self.outcome = outcome
    }

    private static func commandStoreContext(_ command: JournalCommand) -> (scope: Scope, generations: ContextGenerations)? {
        switch command {
        case .admit(let plan, _), .admitBackupChild(let plan, _, _): (plan.context.scope, plan.context.generations)
        case .authorizeBackupChild(_, let childPlan, _): (childPlan.context.scope, childPlan.context.generations)
        case .transition(let before, _, _): (before.scope, before.generations)
        case .commitOutcome(let event, _), .publishOutbox(let event):
            event.terminalSnapshot.map { ($0.scope, $0.generations) }
        case .saveRecoveryProposal(let plan): (plan.scope, plan.generations)
        case .read(_, let scope, let generations, _): (scope, generations)
        }
    }

    private static func commandAttemptID(_ command: JournalCommand) -> AttemptID? {
        switch command {
        case .admit(_, let initial): initial.attemptID
        case .authorizeBackupChild(let parent, _, _): parent.attemptID
        case .admitBackupChild(_, let initial, _): initial.attemptID
        case .transition(let before, _, _): before.attemptID
        case .commitOutcome(let event, _), .publishOutbox(let event): event.attemptID
        case .saveRecoveryProposal(let plan): plan.attemptID
        case .read: nil
        }
    }


    public var certainty: EffectCertainty {
        switch outcome {
        case .unknown: .unknown
        case .outcomeCommitted(let event, _): event.effectCertainty ?? .confirmed
        default: .confirmed
        }
    }

    public var description: String { "JournalReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

/// Migration checks are named, bounded facts rather than arbitrary payloads or recovery policy.
public enum MigrationPrerequisite: String, CaseIterable, Hashable, Sendable {
    case sourceIntegrity
    case destinationCompatibility
    case mappingValidation
    case lastGoodRecovery
}

public struct MigrationPlan: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let source: StoreSchema
    public let destination: StoreSchema
    public let expectedRevision: StoreRevision
    public let scope: Scope
    public let generations: ContextGenerations
    public let deadline: MonotonicDeadline
    public let requiredPrerequisites: Set<MigrationPrerequisite>

    public init(
        id: UUID,
        source: StoreSchema,
        destination: StoreSchema,
        expectedRevision: StoreRevision,
        scope: Scope,
        generations: ContextGenerations,
        deadline: MonotonicDeadline,
        requiredPrerequisites: Set<MigrationPrerequisite>
    ) throws {
        guard source.id == destination.id,
              destination.version > source.version,
              expectedRevision.schemaID == source.id,
              expectedRevision.schemaVersion == source.version,
              expectedRevision.scope == scope,
              expectedRevision.generations == generations,
              !requiredPrerequisites.isEmpty else {
            throw PersistenceContractFailure.invalid(scope: scope)
        }
        self.id = id
        self.source = source
        self.destination = destination
        self.expectedRevision = expectedRevision
        self.scope = scope
        self.generations = generations
        self.deadline = deadline
        self.requiredPrerequisites = requiredPrerequisites
    }

    public func validate(at now: MonotonicInstant) throws {
        if Task.isCancelled { throw PersistenceContractFailure.cancelled(scope: scope) }
        guard !deadline.isExpired(at: now) else { throw PersistenceContractFailure.expired(scope: scope) }
    }

    public var description: String { "MigrationPlan(<redacted>)" }
    public var debugDescription: String { description }
}

public struct MigrationEvidence: Hashable, Sendable {
    public let verifiedPrerequisites: Set<MigrationPrerequisite>
    public let evidence: RedactedEvidence

    public init(verifiedPrerequisites: Set<MigrationPrerequisite>, evidence: RedactedEvidence) throws {
        guard !verifiedPrerequisites.isEmpty,
              evidence.level == .independentlyObserved || evidence.level == .cryptographicallyVerified else {
            throw PersistenceContractFailure.invalid()
        }
        self.verifiedPrerequisites = verifiedPrerequisites
        self.evidence = evidence
    }
}

public struct MigrationReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Outcome: Hashable, Sendable {
        case completed(StoreRevision, MigrationEvidence)
        case rejected(Failure, lastGoodRevision: StoreRevision)
        case interrupted(Failure, lastGoodRevision: StoreRevision)
        case unknown(Failure, lastGoodRevision: StoreRevision)
    }

    public let planID: UUID
    public let sourceRevision: StoreRevision
    public let outcome: Outcome

    public init(plan: MigrationPlan, outcome: Outcome) throws {
        switch outcome {
        case .completed(let revision, let evidence):
            guard revision.schemaID == plan.destination.id,
                  revision.schemaVersion == plan.destination.version,
                  revision.scope == plan.scope,
                  revision.generations == plan.generations,
                  revision.value == (try plan.expectedRevision.successor()).value,
                  plan.requiredPrerequisites.isSubset(of: evidence.verifiedPrerequisites) else {
                throw PersistenceContractFailure.make(.invariantViolation, scope: plan.scope, phase: .committing)
            }
        case .rejected(let failure, let lastGood):
            guard lastGood == plan.expectedRevision,
                  (failure.effectCertainty == .unavailable || failure.effectCertainty == .cancelled),
                  failure.scope == nil || failure.scope == plan.scope else {
                throw PersistenceContractFailure.make(.invariantViolation, scope: plan.scope, phase: .committing)
            }
        case .interrupted(let failure, let lastGood):
            guard lastGood == plan.expectedRevision,
                  failure.effectCertainty == .partial,
                  failure.scope == nil || failure.scope == plan.scope else {
                throw PersistenceContractFailure.make(.invariantViolation, scope: plan.scope, phase: .committing)
            }
        case .unknown(let failure, let lastGood):
            guard failure.code == .unknownOutcome,
                  failure.effectCertainty == .unknown,
                  lastGood == plan.expectedRevision,
                  failure.scope == nil || failure.scope == plan.scope else {
                throw PersistenceContractFailure.make(.invariantViolation, scope: plan.scope, phase: .committing)
            }
        }
        planID = plan.id
        sourceRevision = plan.expectedRevision
        self.outcome = outcome
    }

    public var certainty: EffectCertainty {
        switch outcome {
        case .completed: .confirmed
        case .rejected(let failure, _): failure.effectCertainty
        case .interrupted: .partial
        case .unknown: .unknown
        }
    }

    public var description: String { "MigrationReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

/// External adapter boundary for M17. The declaration promises no Core Data, Keychain, or filesystem behavior.
public protocol PersistenceSecurityPort: Sendable {
    func open(_ schema: StoreSchema) async throws -> StoreReadiness
    func commit(_ batch: OwnerMutationBatch, expectedRevision: StoreRevision) async throws -> CommitReceipt
    func vault(_ command: VaultCommand, authorization: VaultScope) async throws -> VaultReceipt
    func files(_ command: ProtectedFileCommand, authorization: FileScope) async throws -> FileReceipt
    func journal(_ command: JournalCommand, owner: OperationOwner) async throws -> JournalReceipt
    func journal(
        _ command: JournalCommand,
        owner: OperationOwner,
        recovery: JournalRecoveryMetadata
    ) async throws -> JournalReceipt
    func migrate(_ plan: MigrationPlan) async throws -> MigrationReceipt
}

public extension PersistenceSecurityPort {
    /// Existing adapters fail closed until they implement the same-transaction recovery write.
    func journal(
        _ command: JournalCommand,
        owner: OperationOwner,
        recovery: JournalRecoveryMetadata
    ) async throws -> JournalReceipt {
        try recovery.validate(command: command, owner: owner)
        throw PersistenceContractFailure.make(.unavailable)
    }
}

/// One private installation-wide P18 reservation. Only M14 selects a transition.
/// Requested phases are durable before the corresponding OS call and never replayed.
public struct CellularRestorationRecord: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Phase: String, Codable, Sendable {
        case reserved, offRequested, offAcknowledged, offObserved, onRequested, onAcknowledged

        public func allows(_ next: Phase) -> Bool {
            switch (self, next) {
            case (.reserved, .offRequested), (.offRequested, .offAcknowledged),
                 (.offRequested, .offObserved), (.offAcknowledged, .offObserved),
                 (.offObserved, .onRequested), (.onRequested, .onAcknowledged): true
            default: false
            }
        }
    }

    public let plan: CellularRestorationPlan
    public let phase: Phase
    public let storeRevision: StoreRevision

    public init(plan: CellularRestorationPlan, phase: Phase, storeRevision: StoreRevision) throws {
        guard plan.originalState == .enabled, storeRevision.value > 0,
              storeRevision.scope == plan.work.scope, storeRevision.generations == plan.work.generations else {
            throw PersistenceContractFailure.invalid(scope: plan.work.scope)
        }
        self.plan = plan
        self.phase = phase
        self.storeRevision = storeRevision
    }
    public var description: String { "CellularRestorationRecord(<redacted>)" }
    public var debugDescription: String { description }
}

public enum CellularRestorationChange: Sendable {
    case reserve(CellularRestorationPlan)
    case advance(CellularRestorationRecord, CellularRestorationRecord.Phase)
    case finish(CellularRestorationRecord, Resolution)

    public enum Resolution: String, Codable, Sendable { case notSubmitted, observedOriginal }
}

public protocol CellularRestorationStore: Sendable {
    func pendingCellularRestoration() async throws -> CellularRestorationRecord?
    func commitCellularRestoration(_ change: CellularRestorationChange, deadline: MonotonicDeadline) async throws
}
