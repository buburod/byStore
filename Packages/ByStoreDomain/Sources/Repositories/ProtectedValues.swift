import Foundation

/// Business owner of protected data. M17 supplies storage mechanics, not business authorization.
public enum ProtectedValueOwner: String, CaseIterable, Codable, Hashable, Sendable {
    case appPresentation
    case accounts
    case anisette
    case identities
    case pairing
    case accountTransfer
    case backup
    case diagnostics
    case provisioning
    case artifacts
    case appManagement
}

/// Closed purpose vocabulary prevents a capability from being retargeted with caller-provided text.
public enum ProtectedValuePurpose: String, CaseIterable, Codable, Hashable, Sendable {
    case accountCredential
    case accountChallenge
    case providerChallenge
    case providerState
    case providerRegistryExport
    case anisetteHeaderExport
    case signingKey
    case identityImportPassword
    case identityCertificateMaterial
    case identityExport
    case identityKeyCopy
    case pairingCredential
    case pairingChallenge
    case pairingExport
    case accountTransfer
    case backup
    case diagnosticsExport
    case databaseImageExport
    case exportPassphrase
}

/// Owner-supplied data classification; this does not select a platform storage mechanism.
public enum SecretProtectionClass: String, CaseIterable, Codable, Hashable, Sendable {
    case accountCredential
    case providerState
    case signingKey
    case identityCertificateMaterial
    case pairingCredential
    case transferMaterial
    case backupMaterial
}

/// Transient, owner-bound reference to input held outside Domain. It contains no secret bytes
/// or operating-system handle and is intentionally not Codable.
public struct SecretInput: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Opaque lookup identity for the owner adapter's private in-memory input slot.
    public let id: UUID
    public let issuer: ProtectedValueOwner
    public let intendedConsumer: ProtectedValueOwner
    public let purpose: ProtectedValuePurpose
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let deadline: MonotonicDeadline

    public init(
        id: UUID,
        issuer: ProtectedValueOwner,
        intendedConsumer: ProtectedValueOwner,
        purpose: ProtectedValuePurpose,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        deadline: MonotonicDeadline
    ) {
        self.id = id
        self.issuer = issuer
        self.intendedConsumer = intendedConsumer
        self.purpose = purpose
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.deadline = deadline
    }

    /// Checks the immutable binding before an owner adapter attempts its atomic claim.
    /// This pure check does not claim, lend or clear the backing input.
    public func validate(
        issuer expectedIssuer: ProtectedValueOwner,
        consumer expectedConsumer: ProtectedValueOwner,
        purpose expectedPurpose: ProtectedValuePurpose,
        operation expectedOperation: OperationIdentity,
        scope expectedScope: Scope,
        generations expectedGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        guard !deadline.isExpired(at: now) else {
            throw ProtectedValueFailure.deadlineExceeded()
        }
        guard issuer == expectedIssuer,
              intendedConsumer == expectedConsumer,
              purpose == expectedPurpose else {
            throw ProtectedValueFailure.invalidInput()
        }
        guard operation == expectedOperation,
              scope == expectedScope,
              generations == expectedGenerations else {
            throw ProtectedValueFailure.staleContext()
        }
    }

    public var description: String { "SecretInput(<redacted>)" }
    public var debugDescription: String { description }
}

/// The one-use protected input accepted by M12 for an account-transfer import. It wraps the
/// existing M17 input handle with a transfer-specific consumer and purpose, without carrying
/// bytes, a path, or a platform resource. M17 still owns the atomic claim; validation here is
/// only a pure check of the immutable binding.
public struct ProtectedTransferInput: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private let input: SecretInput

    public var id: UUID { input.id }
    public var operation: OperationIdentity { input.operation }
    public var scope: Scope { input.scope }
    public var generations: ContextGenerations { input.generations }
    public var deadline: MonotonicDeadline { input.deadline }

    public init(input: SecretInput) throws {
        guard input.issuer == .appPresentation,
              input.intendedConsumer == .accountTransfer,
              input.purpose == .accountTransfer else {
            throw ProtectedValueFailure.invalidInput()
        }
        self.input = input
    }

    /// Checks the exact M12 transfer binding but does not claim, consume, decrypt, or stage it.
    public func validate(
        operation expectedOperation: OperationIdentity,
        scope expectedScope: Scope,
        generations expectedGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        guard !Task.isCancelled else {
            throw ProtectedValueFailure.cancelled(operation: operation, scope: scope)
        }
        try input.validate(
            issuer: .appPresentation,
            consumer: .accountTransfer,
            purpose: .accountTransfer,
            operation: expectedOperation,
            scope: expectedScope,
            generations: expectedGenerations,
            at: now
        )
    }

    public var description: String { "ProtectedTransferInput(<redacted>)" }
    public var debugDescription: String { description }
}

/// Opaque, scoped vault identity. This metadata is persistable only in the owner record
/// permitted by its entity contract.
public struct SecretRef: Hashable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let owner: ProtectedValueOwner
    public let purpose: ProtectedValuePurpose
    public let scope: Scope
    public let generations: ContextGenerations
    public let protectionClass: SecretProtectionClass

    public init(
        id: UUID,
        owner: ProtectedValueOwner,
        purpose: ProtectedValuePurpose,
        scope: Scope,
        generations: ContextGenerations,
        protectionClass: SecretProtectionClass
    ) {
        self.id = id
        self.owner = owner
        self.purpose = purpose
        self.scope = scope
        self.generations = generations
        self.protectionClass = protectionClass
    }

    public func validate(
        owner expectedOwner: ProtectedValueOwner,
        purpose expectedPurpose: ProtectedValuePurpose,
        scope expectedScope: Scope,
        generations expectedGenerations: ContextGenerations,
        protectionClass expectedProtectionClass: SecretProtectionClass
    ) throws {
        guard owner == expectedOwner,
              purpose == expectedPurpose,
              protectionClass == expectedProtectionClass else {
            throw ProtectedValueFailure.invalidInput()
        }
        guard scope == expectedScope, generations == expectedGenerations else {
            throw ProtectedValueFailure.staleContext()
        }
    }

    public var description: String { "SecretRef(<redacted>)" }
    public var debugDescription: String { description }
}

/// Owner-authorized export policy. Any passphrase is a distinct consume-once input and is
/// checked at issuance; it is never copied into the resulting lease.
public struct ExportProtection: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Destination: String, CaseIterable, Hashable, Sendable {
        case shareBridge
        case documentPicker
        case helperTransfer
    }

    public enum Format: String, CaseIterable, Hashable, Sendable {
        case pkcs12Identity
        case pairingRecord
        case accountTransfer
        case backupArchive
        case diagnosticsArchive
        case databaseImage
        case providerRegistry
        case anisetteHeaderConfiguration
    }

    /// Sanitized output is limited to diagnostics; secret-bearing exports require encryption.
    public enum Mode: String, CaseIterable, Hashable, Sendable {
        case encrypted
        case sanitized
    }

    public let owner: ProtectedValueOwner
    public let purpose: ProtectedValuePurpose
    /// Opaque recipient identity, never a URL, path, bundle ID or authority by itself.
    public let recipientID: UUID
    public let destination: Destination
    public let format: Format
    public let mode: Mode
    public let explicitConsent: Bool
    public let requiresPassphrase: Bool
    public let passphrase: SecretInput?

    public init(
        owner: ProtectedValueOwner,
        purpose: ProtectedValuePurpose,
        recipientID: UUID,
        destination: Destination,
        format: Format,
        mode: Mode,
        explicitConsent: Bool,
        requiresPassphrase: Bool,
        passphrase: SecretInput?
    ) {
        self.owner = owner
        self.purpose = purpose
        self.recipientID = recipientID
        self.destination = destination
        self.format = format
        self.mode = mode
        self.explicitConsent = explicitConsent
        self.requiresPassphrase = requiresPassphrase
        self.passphrase = passphrase
    }

    /// Validates consent and passphrase binding before the owner creates an export.
    public func validate(
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        guard explicitConsent else {
            throw ProtectedValueFailure.userRejected()
        }
        try validateMode(scope: scope)
        guard purpose != .anisetteHeaderExport || generations.account != nil else {
            throw ProtectedValueFailure.invalidInput()
        }
        if requiresPassphrase && passphrase == nil {
            throw ProtectedValueFailure.invalidInput()
        }
        if let passphrase {
            try passphrase.validate(
                issuer: .appPresentation,
                consumer: owner,
                purpose: .exportPassphrase,
                operation: operation,
                scope: scope,
                generations: generations,
                at: now
            )
        }
    }

    fileprivate func validateMode(scope: Scope) throws {
        let ownerPurposeFormatMatches: Bool
        switch purpose {
        case .identityExport, .identityKeyCopy:
            ownerPurposeFormatMatches = owner == .identities && format == .pkcs12Identity
        case .pairingExport:
            ownerPurposeFormatMatches = owner == .pairing && format == .pairingRecord
        case .accountTransfer:
            ownerPurposeFormatMatches = owner == .accountTransfer && format == .accountTransfer
        case .backup:
            ownerPurposeFormatMatches = owner == .backup && format == .backupArchive
        case .providerRegistryExport:
            ownerPurposeFormatMatches = owner == .anisette && format == .providerRegistry
        case .anisetteHeaderExport:
            ownerPurposeFormatMatches = owner == .anisette && format == .anisetteHeaderConfiguration
                && scope.accountID != nil && scope.teamID == nil && scope.deviceID == nil
                && scope.appID == nil && scope.sourceID == nil
        case .diagnosticsExport:
            ownerPurposeFormatMatches = owner == .diagnostics && format == .diagnosticsArchive
        case .databaseImageExport:
            ownerPurposeFormatMatches = owner == .diagnostics && format == .databaseImage && mode == .encrypted
                && scope.accountID == nil && scope.teamID == nil && scope.deviceID == nil
                && scope.appID == nil && scope.sourceID == nil
        default:
            ownerPurposeFormatMatches = false
        }
        let sanitizedModeMatches = mode != .sanitized
            || (owner == .diagnostics
                && purpose == .diagnosticsExport
                && format == .diagnosticsArchive)
        let destinationMatches = destination != .helperTransfer || owner == .backup

        guard ownerPurposeFormatMatches, sanitizedModeMatches, destinationMatches else {
            throw ProtectedValueFailure.invalidInput()
        }
    }

    public var description: String { "ExportProtection(<redacted>)" }
    public var debugDescription: String { description }
}

/// Opaque, transient claim on one immutable staged output and one exact handoff.
/// Atomic claim, active-read draining and cleanup remain adapter responsibilities.
public struct ExportLease: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let stagedOutputID: UUID
    public let rootID: UUID
    public let handoffID: UUID
    public let owner: ProtectedValueOwner
    public let purpose: ProtectedValuePurpose
    public let recipientID: UUID
    public let destination: ExportProtection.Destination
    public let format: ExportProtection.Format
    public let mode: ExportProtection.Mode
    public let requiresPassphrase: Bool
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let deadline: MonotonicDeadline

    public init(
        id: UUID,
        stagedOutputID: UUID,
        rootID: UUID,
        handoffID: UUID,
        owner: ProtectedValueOwner,
        protection: ExportProtection,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        deadline: MonotonicDeadline,
        issuedAt now: MonotonicInstant
    ) throws {
        try protection.validate(operation: operation, scope: scope, generations: generations, at: now)
        guard !deadline.isExpired(at: now) else {
            throw ProtectedValueFailure.deadlineExceeded()
        }
        guard protection.owner == owner else {
            throw ProtectedValueFailure.invalidInput()
        }
        self.id = id
        self.stagedOutputID = stagedOutputID
        self.rootID = rootID
        self.handoffID = handoffID
        self.owner = owner
        self.purpose = protection.purpose
        self.recipientID = protection.recipientID
        self.destination = protection.destination
        self.format = protection.format
        self.mode = protection.mode
        self.requiresPassphrase = protection.requiresPassphrase
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.deadline = deadline
    }

    /// Confirms owner, policy, handoff and live context before an adapter claim. Does not consume.
    public func validate(
        owner expectedOwner: ProtectedValueOwner,
        protection expectedProtection: ExportProtection,
        handoffID expectedHandoffID: UUID,
        operation expectedOperation: OperationIdentity,
        scope expectedScope: Scope,
        generations expectedGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        guard !deadline.isExpired(at: now) else {
            throw ProtectedValueFailure.deadlineExceeded()
        }
        guard expectedProtection.explicitConsent else {
            throw ProtectedValueFailure.userRejected()
        }
        try expectedProtection.validateMode(scope: expectedScope)
        guard owner == expectedOwner,
              owner == expectedProtection.owner,
              purpose == expectedProtection.purpose,
              recipientID == expectedProtection.recipientID,
              destination == expectedProtection.destination,
              format == expectedProtection.format,
              mode == expectedProtection.mode,
              requiresPassphrase == expectedProtection.requiresPassphrase,
              handoffID == expectedHandoffID else {
            throw ProtectedValueFailure.invalidInput()
        }
        guard operation == expectedOperation,
              scope == expectedScope,
              generations == expectedGenerations else {
            throw ProtectedValueFailure.staleContext()
        }
    }

    public var description: String { "ExportLease(<redacted>)" }
    public var debugDescription: String { description }
}

/// Allowlisted operations for a protected file root. It never contains a filesystem path.
public enum FileAction: String, CaseIterable, Codable, Hashable, Sendable {
    case read
    case write
    case enumerate
    case copy
    case rename
    case delete
}

/// Transient scope for one protected root, owner, attempt, scope and validity interval.
public struct FileScope: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rootID: UUID
    public let owner: ProtectedValueOwner
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let allowedActions: Set<FileAction>
    public let deadline: MonotonicDeadline

    public init(
        rootID: UUID,
        owner: ProtectedValueOwner,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        allowedActions: Set<FileAction>,
        deadline: MonotonicDeadline
    ) throws {
        guard !allowedActions.isEmpty else {
            throw ProtectedValueFailure.invalidInput()
        }
        self.rootID = rootID
        self.owner = owner
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.allowedActions = allowedActions
        self.deadline = deadline
    }

    public func validate(
        action: FileAction,
        owner expectedOwner: ProtectedValueOwner,
        operation expectedOperation: OperationIdentity,
        scope expectedScope: Scope,
        generations expectedGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        guard !deadline.isExpired(at: now) else {
            throw ProtectedValueFailure.deadlineExceeded()
        }
        guard allowedActions.contains(action), owner == expectedOwner else {
            throw ProtectedValueFailure.invalidInput()
        }
        guard operation == expectedOperation,
              scope == expectedScope,
              generations == expectedGenerations else {
            throw ProtectedValueFailure.staleContext()
        }
    }

    public var description: String { "FileScope(<redacted>)" }
    public var debugDescription: String { description }
}

/// Deletion authority names only an existing typed pairing or backup identity and row revision.
public struct DeleteAuthorization: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Target: Hashable, Sendable {
        case pairing(PairingRecordIdentity, expectedRevision: UInt64)
        case backup(BackupID, expectedRevision: UInt64)
    }

    public let id: UUID
    public let target: Target
    public let owner: ProtectedValueOwner
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let deadline: MonotonicDeadline

    public init(
        id: UUID,
        target: Target,
        owner: ProtectedValueOwner,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        deadline: MonotonicDeadline
    ) throws {
        guard Self.owner(owner, matches: target) else {
            throw ProtectedValueFailure.invalidInput()
        }
        self.id = id
        self.target = target
        self.owner = owner
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.deadline = deadline
    }

    /// Checks exact subject/revision and live context before the business owner performs deletion.
    public func validate(
        target expectedTarget: Target,
        currentRevision: UInt64,
        owner expectedOwner: ProtectedValueOwner,
        operation expectedOperation: OperationIdentity,
        scope expectedScope: Scope,
        generations expectedGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        guard !deadline.isExpired(at: now) else {
            throw ProtectedValueFailure.deadlineExceeded()
        }
        guard owner == expectedOwner,
              Self.owner(expectedOwner, matches: expectedTarget),
              target == expectedTarget else {
            throw ProtectedValueFailure.invalidInput()
        }
        guard Self.expectedRevision(of: target) == currentRevision else {
            throw ProtectedValueFailure.staleContext()
        }
        guard operation == expectedOperation,
              scope == expectedScope,
              generations == expectedGenerations else {
            throw ProtectedValueFailure.staleContext()
        }
    }

    private static func owner(_ owner: ProtectedValueOwner, matches target: Target) -> Bool {
        switch target {
        case .pairing: owner == .pairing
        case .backup: owner == .backup
        }
    }

    private static func expectedRevision(of target: Target) -> UInt64 {
        switch target {
        case .pairing(_, let revision), .backup(_, let revision): revision
        }
    }

    public var description: String { "DeleteAuthorization(<redacted>)" }
    public var debugDescription: String { description }
}

private enum ProtectedValueFailure {
    static func invalidInput() -> Failure {
        make(code: .invalidInput, retry: .never, certainty: .unavailable, recovery: .none)
    }

    static func staleContext() -> Failure {
        make(code: .staleGeneration, retry: .newAttempt, certainty: .unavailable, recovery: .startNewAttempt)
    }

    static func deadlineExceeded() -> Failure {
        make(code: .deadlineExceeded, retry: .newAttempt, certainty: .unavailable, recovery: .startNewAttempt)
    }

    static func userRejected() -> Failure {
        make(
            domain: .userInteraction,
            code: .userRejected,
            phase: .awaitingDecision,
            retry: .userAction,
            certainty: .cancelled,
            recovery: .none
        )
    }

    static func cancelled(operation: OperationIdentity, scope: Scope) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .cancellation,
                code: .cancelled,
                phase: .validating,
                retry: .newAttempt,
                effectCertainty: .cancelled,
                recoveryAction: .startNewAttempt
            ),
            operationID: operation.operationID,
            attemptID: operation.attemptID,
            scope: scope
        )
    }

    private static func make(
        domain: FailureDomain = .security,
        code: FailureCode,
        phase: FailurePhase = .validating,
        retry: RetryDisposition,
        certainty: EffectCertainty,
        recovery: RecoveryAction
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: phase,
                retry: retry,
                effectCertainty: certainty,
                recoveryAction: recovery
            )
        )
    }
}
