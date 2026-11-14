import Foundation

private enum BackupContractFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .security,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        operation: OperationIdentity? = nil,
        scope: Scope? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: code == .deadlineExceeded ? .observing : .validating,
                retry: retry,
                effectCertainty: certainty,
                recoveryAction: recovery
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
        make(.staleGeneration, retry: .newAttempt, recovery: .startNewAttempt, operation: operation, scope: scope)
    }

    static func expired(_ operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(
            .deadlineExceeded,
            domain: .cancellation,
            retry: .afterReconciliation,
            recovery: .reconcileEffect,
            operation: operation,
            scope: scope
        )
    }

    static func cancelled(_ operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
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

    static func uncertain(_ operation: OperationIdentity, scope: Scope) -> Failure {
        make(
            .unknownOutcome,
            certainty: .unknown,
            retry: .afterReconciliation,
            recovery: .reconcileEffect,
            operation: operation,
            scope: scope
        )
    }
}

private func backupTextIsValid(_ value: String, maximumUTF8Count: Int) -> Bool {
    !value.isEmpty
        && value.utf8.count <= maximumUTF8Count
        && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
}

private func backupBundleIdentifierIsValid(_ value: String) -> Bool {
    guard backupTextIsValid(value, maximumUTF8Count: 255) else { return false }
    let components = value.split(separator: ".", omittingEmptySubsequences: false)
    return components.count >= 2 && components.allSatisfy { component in
        !component.isEmpty && component.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }
}

private extension InstalledApplicationRecord {
    var allBackupAppGroups: [AccountTeamResourceKey] {
        Array(Set(appGroups + extensions.flatMap(\.appGroups)))
            .sorted { $0.resourceID.rawValue < $1.resourceID.rawValue }
    }
}

/// The only app-data roots supported by CON-M12. Device-wide data, Keychain and arbitrary
/// containers are intentionally absent from this vocabulary.
public enum BackupDataRoot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case documents
    case library
    case appGroup(AccountTeamResourceKey)

    fileprivate var sortKey: String {
        switch self {
        case .documents: "0:documents"
        case .library: "1:library"
        case .appGroup(let key): "2:\(key.resourceID.rawValue)"
        }
    }

    fileprivate func isAuthorized(for application: InstalledApplicationRecord) -> Bool {
        switch self {
        case .documents, .library:
            true
        case .appGroup(let key):
            key.kind == .appGroup
                && application.allBackupAppGroups.contains(key)
                && key.accountTeam.accountID == application.scope.accountID
                && key.accountTeam.appleTeamID == application.scope.teamID
        }
    }

    fileprivate func isAuthorized(
        for installedKey: InstalledApplicationKey,
        scope: Scope,
        appGroups: [AccountTeamResourceKey]
    ) -> Bool {
        switch self {
        case .documents, .library:
            true
        case .appGroup(let key):
            key.kind == .appGroup
                && appGroups.contains(key)
                && key.accountTeam.accountID == scope.accountID
                && key.accountTeam.appleTeamID == scope.teamID
                && installedKey.deviceID == scope.deviceID
        }
    }

    public var description: String { "BackupDataRoot(<redacted>)" }
    public var debugDescription: String { description }
}

/// A normalized, root-relative path. Raw absolute paths and traversal components are rejected.
public struct BackupRelativePath: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String

    public init(rawValue: String) throws {
        let components = rawValue.split(separator: "/", omittingEmptySubsequences: false)
        guard !rawValue.hasPrefix("/"),
              !rawValue.hasPrefix("~"),
              !rawValue.contains("\\"),
              !rawValue.contains("://"),
              rawValue.utf8.count <= ArchivePolicy.maximumPathUTF8Bytes,
              components.count <= ArchivePolicy.maximumPathDepth,
              !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              components.first?.contains(":") != true,
              !rawValue.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw BackupContractFailure.invalid()
        }
        self.rawValue = rawValue
    }

    public var description: String { "BackupRelativePath(<redacted>)" }
    public var debugDescription: String { description }
}

/// Opaque reference and integrity metadata for one captured regular file.
public struct BackupContentReference: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let byteCount: UInt64
    public let digest: SHA256Digest

    public init(id: UUID, byteCount: UInt64, digest: SHA256Digest) throws {
        guard byteCount <= ArchivePolicy.maximumEntryExpandedBytes else { throw BackupContractFailure.invalid() }
        self.id = id
        self.byteCount = byteCount
        self.digest = digest
    }

    public var description: String { "BackupContentReference(<protected reference>)" }
    public var debugDescription: String { description }
}

public enum BackupManifestEntryKind: Hashable, Sendable {
    case file
    case directory
    case symbolicLink(target: BackupRelativePath)
}

/// Bounded manifest entry. Its content ref is opaque and never contains a filesystem path.
public struct BackupManifestEntry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let root: BackupDataRoot
    public let path: BackupRelativePath
    public let kind: BackupManifestEntryKind
    public let byteCount: UInt64
    public let digest: SHA256Digest
    public let mode: UInt16
    public let content: BackupContentReference?

    public init(
        root: BackupDataRoot,
        path: BackupRelativePath,
        kind: BackupManifestEntryKind,
        byteCount: UInt64,
        digest: SHA256Digest,
        mode: UInt16,
        content: BackupContentReference?
    ) throws {
        guard mode <= 0o777 else { throw BackupContractFailure.invalid() }
        switch kind {
        case .file:
            guard byteCount <= ArchivePolicy.maximumEntryExpandedBytes,
                  let content,
                  content.byteCount == byteCount,
                  content.digest == digest else { throw BackupContractFailure.invalid() }
        case .directory:
            guard byteCount == 0, content == nil else { throw BackupContractFailure.invalid() }
        case .symbolicLink(let target):
            guard content == nil,
                  byteCount == UInt64(target.rawValue.utf8.count),
                  byteCount <= ArchivePolicy.maximumPathUTF8Bytes else { throw BackupContractFailure.invalid() }
        }
        self.root = root
        self.path = path
        self.kind = kind
        self.byteCount = byteCount
        self.digest = digest
        self.mode = mode
        self.content = content
    }

    public var description: String { "BackupManifestEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public enum BackupSkipReason: String, CaseIterable, Hashable, Sendable {
    case unavailable
    case unsupportedType
    case unsafeLink
    case quotaExceeded
    case permissionDenied
    case ownerExcluded
}

public struct BackupSkippedEntry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let root: BackupDataRoot
    public let path: BackupRelativePath?
    public let reason: BackupSkipReason

    public init(root: BackupDataRoot, path: BackupRelativePath? = nil, reason: BackupSkipReason) {
        self.root = root
        self.path = path
        self.reason = reason
    }

    public var description: String { "BackupSkippedEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public enum BackupExclusionReason: String, CaseIterable, Hashable, Sendable {
    case keychainOutOfScope
    case managerOwnedContainer
    case ownerPolicy
}

public struct BackupExclusion: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let root: BackupDataRoot
    public let path: BackupRelativePath?
    public let reason: BackupExclusionReason

    public init(root: BackupDataRoot, path: BackupRelativePath? = nil, reason: BackupExclusionReason) {
        self.root = root
        self.path = path
        self.reason = reason
    }

    public var description: String { "BackupExclusion(<redacted>)" }
    public var debugDescription: String { description }
}

public enum BackupManifestCompleteness: String, CaseIterable, Hashable, Sendable {
    case complete
    case incomplete
}

/// Identity/version of the separately installed helper, bound to the exact protected artifact.
public struct BackupHelperIdentity: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let effectiveBundleID: EffectiveBundleID
    public let version: String
    public let artifact: ArtifactRef

    public init(effectiveBundleID: EffectiveBundleID, version: String, artifact: ArtifactRef) throws {
        guard backupBundleIdentifierIsValid(effectiveBundleID.rawValue),
              backupTextIsValid(version, maximumUTF8Count: 128) else { throw BackupContractFailure.invalid() }
        self.effectiveBundleID = effectiveBundleID
        self.version = version
        self.artifact = artifact
    }

    public var description: String { "BackupHelperIdentity(<redacted>)" }
    public var debugDescription: String { description }
}

public enum BackupOperationKind: String, CaseIterable, Hashable, Sendable {
    case manual
    case deactivate
    case activate
    case restore

    public var operationKind: OperationKind {
        switch self {
        case .manual: .backup
        case .deactivate: .deactivate
        case .activate: .activate
        case .restore: .restore
        }
    }
}

/// User/owner intent and immutable source material for an app-data backup operation.
public struct BackupRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumRoots = 2 + 128 + InstalledApplicationRecord.maximumExtensions * 128

    public let kind: BackupOperationKind
    public let target: InstalledApplicationRecord
    public let originalPayload: ArtifactRef
    public let helper: BackupHelperIdentity
    public let roots: [BackupDataRoot]
    public let sourceManifest: BackupManifest?

    public init(
        kind: BackupOperationKind,
        target: InstalledApplicationRecord,
        originalPayload: ArtifactRef,
        helper: BackupHelperIdentity,
        roots: [BackupDataRoot],
        sourceManifest: BackupManifest? = nil
    ) throws {
        guard roots.count >= 2,
              roots.count <= Self.maximumRoots,
              Set(roots).count == roots.count,
              roots.contains(.documents),
              roots.contains(.library),
              roots.allSatisfy({ $0.isAuthorized(for: target) }),
              target.activity != .tombstone else { throw BackupContractFailure.invalid(scope: target.scope) }

        switch kind {
        case .manual:
            guard target.activity == .active, sourceManifest == nil else {
                throw BackupContractFailure.invalid(scope: target.scope)
            }
        case .deactivate:
            guard target.activity == .active, sourceManifest == nil else {
                throw BackupContractFailure.invalid(scope: target.scope)
            }
        case .activate:
            guard target.activity == .inactive, let sourceManifest,
                  sourceManifest.completeness == .complete else {
                throw BackupContractFailure.invalid(scope: target.scope)
            }
        case .restore:
            guard let sourceManifest, sourceManifest.completeness == .complete else {
                throw BackupContractFailure.invalid(scope: target.scope)
            }
        }
        if let sourceManifest {
            guard sourceManifest.scope == target.scope,
                  sourceManifest.installedApplicationID == target.installedApplicationID,
                  sourceManifest.installedKey == target.key,
                  sourceManifest.originalBundleID == target.originalMainBundleID else {
                throw BackupContractFailure.stale(scope: target.scope)
            }
        }
        guard !Task.isCancelled else { throw BackupContractFailure.cancelled(scope: target.scope) }
        self.kind = kind
        self.target = target
        self.originalPayload = originalPayload
        self.helper = helper
        self.roots = roots.sorted { $0.sortKey < $1.sortKey }
        self.sourceManifest = sourceManifest
    }

    public func validate(selection: SelectionContext, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw BackupContractFailure.cancelled(scope: selection.scope) }
        guard !selection.deadline.isExpired(at: now) else { throw BackupContractFailure.expired(scope: selection.scope) }
        guard selection.scope == target.scope,
              selection.selectedApplications.count == 1,
              selection.selectedApplications.contains(.installed(
                  id: target.installedApplicationID,
                  key: target.key,
                  revision: target.revision
              )),
              selection.expectedInstalledRevisions == [InstalledApplicationRevisionBinding(
                  installedApplicationID: target.installedApplicationID,
                  key: target.key,
                  revision: target.revision
              )] else { throw BackupContractFailure.stale(scope: selection.scope) }
    }

    public var description: String { "BackupRequest(<redacted>)" }
    public var debugDescription: String { description }
}

public enum BackupEffect: String, CaseIterable, Hashable, Sendable {
    case installHelper
    case captureAppData
    case validateManifest
    case restoreAppData
    case reinstallOriginal
    case verifyOriginal
    case removeHelper
    case verifyHelperRemoval
    case commitActivity
}

/// A plan freezes all identities and protected recovery references before an owner admits effects.
public struct BackupPlan: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let request: BackupRequest
    public let selection: SelectionContext
    public let operation: OperationIdentity
    public let planVersion: OperationPlanVersion
    public let reservedBackupRecordID: BackupRecordID
    public let helperNonce: UUID
    public let expectedTransferRootID: UUID
    public let expectedEffects: [BackupEffect]
    public let lastGoodBackup: BackupManifest?

    public var owner: OperationOwner { .backups }
    public var operationKind: OperationKind { request.kind.operationKind }
    public var scope: Scope { selection.scope }
    public var generations: ContextGenerations { selection.generations }
    public var deadline: MonotonicDeadline { selection.deadline }
    public var target: InstalledApplicationRecord { request.target }
    public var originalPayload: ArtifactRef { request.originalPayload }
    public var originalSigner: InstalledSignerReference? { request.target.signer }
    public var originalAppGroups: [AccountTeamResourceKey] { request.target.allBackupAppGroups }
    public var helper: BackupHelperIdentity { request.helper }

    public init(
        request: BackupRequest,
        selection: SelectionContext,
        operation: OperationIdentity,
        planVersion: OperationPlanVersion,
        reservedBackupRecordID: BackupRecordID,
        helperNonce: UUID,
        expectedTransferRootID: UUID,
        lastGoodBackup: BackupManifest? = nil,
        issuedAt now: MonotonicInstant
    ) throws {
        try request.validate(selection: selection, at: now)
        guard planVersion.revision > 0,
              operation.operationID.rawValue != operation.parentOperationID?.rawValue,
              lastGoodBackup.map({
                  $0.scope == selection.scope
                      && $0.installedApplicationID == request.target.installedApplicationID
                      && $0.installedKey == request.target.key
                      && $0.originalBundleID == request.target.originalMainBundleID
              }) ?? true else {
            throw BackupContractFailure.invalid(operation, scope: selection.scope)
        }
        guard !Task.isCancelled else { throw BackupContractFailure.cancelled(operation, scope: selection.scope) }
        self.request = request
        self.selection = selection
        self.operation = operation
        self.planVersion = planVersion
        self.reservedBackupRecordID = reservedBackupRecordID
        self.helperNonce = helperNonce
        self.expectedTransferRootID = expectedTransferRootID
        self.expectedEffects = Self.effects(for: request.kind)
        self.lastGoodBackup = lastGoodBackup
    }

    private static func effects(for kind: BackupOperationKind) -> [BackupEffect] {
        switch kind {
        case .manual: [.installHelper, .captureAppData, .validateManifest, .reinstallOriginal, .verifyOriginal]
        case .deactivate: [.installHelper, .captureAppData, .validateManifest, .removeHelper, .verifyHelperRemoval, .commitActivity]
        case .activate: [.installHelper, .restoreAppData, .validateManifest, .reinstallOriginal, .verifyOriginal, .commitActivity]
        case .restore: [.installHelper, .restoreAppData, .validateManifest, .reinstallOriginal, .verifyOriginal]
        }
    }

    public func validate(
        currentScope: Scope,
        currentSelections: [ApplicationSelection],
        currentConfigurationRevision: ConfigurationRevision,
        currentGenerations: ContextGenerations,
        currentInstalledRevisions: [InstalledAppID: InstalledApplicationRevision],
        at now: MonotonicInstant
    ) throws {
        do {
            try selection.validate(
                currentScope: currentScope,
                currentSelections: currentSelections,
                currentConfigurationRevision: currentConfigurationRevision,
                currentGenerations: currentGenerations,
                currentInstalledRevisions: currentInstalledRevisions,
                at: now
            )
        } catch let failure as Failure {
            throw failure
        }
        try request.validate(selection: selection, at: now)
    }

    /// Validates a helper callback against the frozen operation, nonce, scope, generations and
    /// reserved record identity. A returned receipt is acknowledgement of evidence intake only.
    public func accept(_ response: HelperResponse, at now: MonotonicInstant) throws -> HelperReceipt {
        if Task.isCancelled { throw BackupContractFailure.cancelled(operation, scope: scope) }
        guard !deadline.isExpired(at: now) else { throw BackupContractFailure.expired(operation, scope: scope) }
        guard response.operation == operation,
              response.helperNonce == helperNonce,
              response.backupID.recordID == reservedBackupRecordID,
              response.scope == scope,
              response.generations == generations,
              response.manifestReceipt.id.kind.rawValue == "backup-manifest",
              response.manifestReceipt.byteCount <= 64 * 1_024 * 1_024,
              response.backupID.manifestDigest.digest == response.manifestReceipt.id.digest.digest else {
            throw BackupContractFailure.stale(operation, scope: scope)
        }
        return try HelperReceipt(response: response, acceptedAt: now)
    }

    public func validateIdempotencyKey(_ key: RequestID) throws {
        guard operation.requestID == key else { throw BackupContractFailure.stale(operation, scope: scope) }
    }

    /// Parent operation linkage identifies the relationship but is not authorization. Before an
    /// M11 child is submitted, the M12 coordinator obtains an exact, one-use ParentLockCapability
    /// from M17 and passes it through the capability-bearing M11 submit overload.
    public var childInstallParentOperationID: OperationID { operation.operationID }

    public var description: String { "BackupPlan(<redacted>)" }
    public var debugDescription: String { description }
}

public struct HelperResponse: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let callbackID: UUID
    public let operation: OperationIdentity
    public let helperNonce: UUID
    public let backupID: BackupID
    public let scope: Scope
    public let generations: ContextGenerations
    public let manifestReceipt: ArtifactRef

    public init(
        callbackID: UUID,
        operation: OperationIdentity,
        helperNonce: UUID,
        backupID: BackupID,
        scope: Scope,
        generations: ContextGenerations,
        manifestReceipt: ArtifactRef
    ) {
        self.callbackID = callbackID
        self.operation = operation
        self.helperNonce = helperNonce
        self.backupID = backupID
        self.scope = scope
        self.generations = generations
        self.manifestReceipt = manifestReceipt
    }

    public var description: String { "HelperResponse(<redacted>)" }
    public var debugDescription: String { description }
}

public struct HelperReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let callbackID: UUID
    public let operation: OperationIdentity
    public let helperNonce: UUID
    public let backupID: BackupID
    public let scope: Scope
    public let generations: ContextGenerations
    public let manifestReceipt: ArtifactRef
    public let acceptedAt: MonotonicInstant

    public init(response: HelperResponse, acceptedAt: MonotonicInstant) throws {
        guard response.manifestReceipt.id.kind.rawValue == "backup-manifest",
              response.manifestReceipt.byteCount <= 64 * 1_024 * 1_024,
              response.backupID.manifestDigest.digest == response.manifestReceipt.id.digest.digest else {
            throw BackupContractFailure.invalid(response.operation, scope: response.scope)
        }
        self.callbackID = response.callbackID
        self.operation = response.operation
        self.helperNonce = response.helperNonce
        self.backupID = response.backupID
        self.scope = response.scope
        self.generations = response.generations
        self.manifestReceipt = response.manifestReceipt
        self.acceptedAt = acceptedAt
    }

    public var description: String { "HelperReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable v1 app-data manifest. Completeness is explicit and never inferred from a helper ack.
public struct BackupManifest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let formatVersion: UInt16 = 1
    public static let maximumExclusions = Int(ArchivePolicy.maximumEntries)
    public static let maximumSkippedEntries = Int(ArchivePolicy.maximumEntries)

    public let id: BackupID
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let installedApplicationID: InstalledAppID
    public let installedKey: InstalledApplicationKey
    public let installedRevision: InstalledApplicationRevision
    public let originalBundleID: OriginalBundleID
    public let effectiveBundleID: EffectiveBundleID
    public let capturedVersion: String
    public let capturedBuild: String?
    public let sourceReleaseID: ReleaseID?
    public let deviceID: DeviceID
    public let accountID: AccountID?
    public let teamID: AppleTeamID?
    public let helper: BackupHelperIdentity
    public let helperNonce: UUID
    public let transferRootID: UUID
    public let capturedAt: Date
    public let operatingSystemVersion: String
    public let profileMappingRevision: UInt64
    public let groupMappingRevision: UInt64
    public let originalPayload: ArtifactRef
    public let originalSigner: InstalledSignerReference?
    public let appGroups: [AccountTeamResourceKey]
    public let expectedRoots: [BackupDataRoot]
    public let capturedRoots: [BackupDataRoot]
    public let exclusions: [BackupExclusion]
    public let skippedEntries: [BackupSkippedEntry]
    public let entries: [BackupManifestEntry]
    public let totalBytes: UInt64
    public let completeness: BackupManifestCompleteness
    public let manifestReceipt: ArtifactRef
    public let integrityEvidence: RedactedEvidence

    public init(
        plan: BackupPlan,
        receipt: HelperReceipt,
        capturedAt: Date,
        operatingSystemVersion: String,
        profileMappingRevision: UInt64,
        groupMappingRevision: UInt64,
        capturedRoots: [BackupDataRoot],
        exclusions: [BackupExclusion] = [],
        skippedEntries: [BackupSkippedEntry] = [],
        entries: [BackupManifestEntry],
        completeness: BackupManifestCompleteness,
        integrityEvidence: RedactedEvidence
    ) throws {
        guard receipt.operation == plan.operation,
              receipt.helperNonce == plan.helperNonce,
              receipt.backupID.recordID == plan.reservedBackupRecordID,
              receipt.scope == plan.scope,
              receipt.generations == plan.generations,
              receipt.manifestReceipt.id.kind.rawValue == "backup-manifest",
              receipt.backupID.manifestDigest.digest == receipt.manifestReceipt.id.digest.digest else {
            throw BackupContractFailure.stale(plan.operation, scope: plan.scope)
        }
        guard integrityEvidence.level == .cryptographicallyVerified,
              integrityEvidence.expectedDigest == receipt.backupID.manifestDigest.digest,
              integrityEvidence.actualDigest == receipt.backupID.manifestDigest.digest else {
            throw BackupContractFailure.invalid(plan.operation, scope: plan.scope)
        }
        guard
              capturedAt.timeIntervalSince1970.isFinite,
              backupTextIsValid(operatingSystemVersion, maximumUTF8Count: 64),
              profileMappingRevision > 0,
              groupMappingRevision > 0,
              capturedRoots.count <= BackupRequest.maximumRoots,
              Set(capturedRoots).count == capturedRoots.count,
              Set(capturedRoots).isSubset(of: Set(plan.request.roots)),
              exclusions.count <= Self.maximumExclusions,
              Set(exclusions).count == exclusions.count,
              skippedEntries.count <= Self.maximumSkippedEntries,
              Set(skippedEntries).count == skippedEntries.count,
              entries.count <= ArchivePolicy.maximumEntries,
              entries.allSatisfy({ plan.request.roots.contains($0.root) }),
              entries.allSatisfy({ capturedRoots.contains($0.root) }),
              entries.allSatisfy({ $0.root.isAuthorized(for: plan.target) }),
              skippedEntries.allSatisfy({ plan.request.roots.contains($0.root) }),
              exclusions.allSatisfy({ plan.request.roots.contains($0.root) }) else {
            throw BackupContractFailure.invalid(plan.operation, scope: plan.scope)
        }

        var seen = Set<String>()
        var total: UInt64 = 0
        for entry in entries {
            let key = entry.root.sortKey + "\u{0}" + entry.path.rawValue
            guard seen.insert(key).inserted else { throw BackupContractFailure.invalid(plan.operation, scope: plan.scope) }
            let (nextTotal, overflow) = total.addingReportingOverflow(entry.byteCount)
            guard !overflow, nextTotal <= ArchivePolicy.maximumExpandedBytes else {
                throw BackupContractFailure.invalid(plan.operation, scope: plan.scope)
            }
            total = nextTotal
        }
        let completeEvidence = Set(capturedRoots) == Set(plan.request.roots)
            && skippedEntries.isEmpty
            && exclusions.isEmpty
        guard (completeness == .complete) == completeEvidence else {
            throw BackupContractFailure.invalid(plan.operation, scope: plan.scope)
        }

        self.id = receipt.backupID
        self.operation = plan.operation
        self.scope = plan.scope
        self.generations = plan.generations
        self.installedApplicationID = plan.target.installedApplicationID
        self.installedKey = plan.target.key
        self.installedRevision = plan.target.revision
        self.originalBundleID = plan.target.originalMainBundleID
        self.effectiveBundleID = plan.target.key.effectiveBundleID
        self.capturedVersion = plan.target.version
        self.capturedBuild = plan.target.build
        self.sourceReleaseID = plan.target.releaseID
        self.deviceID = plan.target.key.deviceID
        self.accountID = plan.scope.accountID
        self.teamID = plan.scope.teamID
        self.helper = plan.helper
        self.helperNonce = plan.helperNonce
        self.transferRootID = plan.expectedTransferRootID
        self.capturedAt = capturedAt
        self.operatingSystemVersion = operatingSystemVersion
        self.profileMappingRevision = profileMappingRevision
        self.groupMappingRevision = groupMappingRevision
        self.originalPayload = plan.originalPayload
        self.originalSigner = plan.originalSigner
        self.appGroups = plan.originalAppGroups
        self.expectedRoots = plan.request.roots
        self.capturedRoots = capturedRoots.sorted { $0.sortKey < $1.sortKey }
        self.exclusions = exclusions
        self.skippedEntries = skippedEntries
        self.entries = entries.sorted {
            let left = $0.root.sortKey + "\u{0}" + $0.path.rawValue
            let right = $1.root.sortKey + "\u{0}" + $1.path.rawValue
            return left < right
        }
        self.totalBytes = total
        self.completeness = completeness
        self.manifestReceipt = receipt.manifestReceipt
        self.integrityEvidence = integrityEvidence
    }

    /// Restores a manifest from its complete immutable fields without recreating a live plan,
    /// helper callback or authorization. All manifest-local structure and scope bindings are
    /// checked again; a caller must separately revalidate any authority needed for a restore.
    public init(
        restoring id: BackupID,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        installedApplicationID: InstalledAppID,
        installedKey: InstalledApplicationKey,
        installedRevision: InstalledApplicationRevision,
        originalBundleID: OriginalBundleID,
        effectiveBundleID: EffectiveBundleID,
        capturedVersion: String,
        capturedBuild: String?,
        sourceReleaseID: ReleaseID?,
        deviceID: DeviceID,
        accountID: AccountID?,
        teamID: AppleTeamID?,
        helper: BackupHelperIdentity,
        helperNonce: UUID,
        transferRootID: UUID,
        capturedAt: Date,
        operatingSystemVersion: String,
        profileMappingRevision: UInt64,
        groupMappingRevision: UInt64,
        originalPayload: ArtifactRef,
        originalSigner: InstalledSignerReference?,
        appGroups: [AccountTeamResourceKey],
        expectedRoots: [BackupDataRoot],
        capturedRoots: [BackupDataRoot],
        exclusions: [BackupExclusion],
        skippedEntries: [BackupSkippedEntry],
        entries: [BackupManifestEntry],
        totalBytes: UInt64,
        completeness: BackupManifestCompleteness,
        manifestReceipt: ArtifactRef,
        integrityEvidence: RedactedEvidence
    ) throws {
        let capturedRootSet = Set(capturedRoots)
        let expectedRootSet = Set(expectedRoots)
        let completeEvidence = capturedRootSet == expectedRootSet
            && skippedEntries.isEmpty
            && exclusions.isEmpty

        var seenPaths = Set<String>()
        var computedBytes: UInt64 = 0
        var entriesAreValid = true
        for entry in entries {
            let pathKey = entry.root.sortKey + "\u{0}" + entry.path.rawValue
            let (nextBytes, overflow) = computedBytes.addingReportingOverflow(entry.byteCount)
            if !seenPaths.insert(pathKey).inserted
                || overflow
                || nextBytes > ArchivePolicy.maximumExpandedBytes {
                entriesAreValid = false
                break
            }
            computedBytes = nextBytes
        }

        guard id.manifestDigest.digest == manifestReceipt.id.digest.digest,
              manifestReceipt.id.kind.rawValue == "backup-manifest",
              integrityEvidence.level == .cryptographicallyVerified,
              integrityEvidence.expectedDigest == id.manifestDigest.digest,
              integrityEvidence.actualDigest == id.manifestDigest.digest,
              capturedAt.timeIntervalSince1970.isFinite,
              backupTextIsValid(operatingSystemVersion, maximumUTF8Count: 64),
              backupTextIsValid(capturedVersion, maximumUTF8Count: 128),
              capturedBuild.map({ backupTextIsValid($0, maximumUTF8Count: 128) }) ?? true,
              profileMappingRevision > 0,
              groupMappingRevision > 0,
              deviceID == installedKey.deviceID,
              scope.deviceID == deviceID,
              scope.accountID == accountID,
              scope.teamID == teamID,
              effectiveBundleID == installedKey.effectiveBundleID,
              appGroups.count <= 128 + InstalledApplicationRecord.maximumExtensions * 128,
              Set(appGroups).count == appGroups.count,
              appGroups.allSatisfy({
                  $0.kind == .appGroup
                      && $0.accountTeam.accountID == accountID
                      && $0.accountTeam.appleTeamID == teamID
              }),
              expectedRoots.count >= 2,
              expectedRoots.count <= BackupRequest.maximumRoots,
              expectedRootSet.count == expectedRoots.count,
              expectedRoots.contains(.documents),
              expectedRoots.contains(.library),
              expectedRoots == expectedRoots.sorted(by: { $0.sortKey < $1.sortKey }),
              capturedRoots.count <= BackupRequest.maximumRoots,
              capturedRootSet.count == capturedRoots.count,
              capturedRootSet.isSubset(of: expectedRootSet),
              capturedRoots == capturedRoots.sorted(by: { $0.sortKey < $1.sortKey }),
              exclusions.count <= Self.maximumExclusions,
              Set(exclusions).count == exclusions.count,
              exclusions.allSatisfy({ expectedRootSet.contains($0.root) }),
              skippedEntries.count <= Self.maximumSkippedEntries,
              Set(skippedEntries).count == skippedEntries.count,
              skippedEntries.allSatisfy({ expectedRootSet.contains($0.root) }),
              entries.count <= ArchivePolicy.maximumEntries,
              entries.allSatisfy({ expectedRootSet.contains($0.root) && capturedRootSet.contains($0.root) }),
              entries.allSatisfy({ $0.root.isAuthorized(for: installedKey, scope: scope, appGroups: appGroups) }),
              entriesAreValid,
              entries == entries.sorted(by: {
                  let lhs = $0.root.sortKey + "\u{0}" + $0.path.rawValue
                  let rhs = $1.root.sortKey + "\u{0}" + $1.path.rawValue
                  return lhs < rhs
              }),
              computedBytes == totalBytes,
              (completeness == .complete) == completeEvidence else {
            throw BackupContractFailure.invalid(operation, scope: scope)
        }

        self.id = id
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.installedApplicationID = installedApplicationID
        self.installedKey = installedKey
        self.installedRevision = installedRevision
        self.originalBundleID = originalBundleID
        self.effectiveBundleID = effectiveBundleID
        self.capturedVersion = capturedVersion
        self.capturedBuild = capturedBuild
        self.sourceReleaseID = sourceReleaseID
        self.deviceID = deviceID
        self.accountID = accountID
        self.teamID = teamID
        self.helper = helper
        self.helperNonce = helperNonce
        self.transferRootID = transferRootID
        self.capturedAt = capturedAt
        self.operatingSystemVersion = operatingSystemVersion
        self.profileMappingRevision = profileMappingRevision
        self.groupMappingRevision = groupMappingRevision
        self.originalPayload = originalPayload
        self.originalSigner = originalSigner
        self.appGroups = appGroups
        self.expectedRoots = expectedRoots
        self.capturedRoots = capturedRoots
        self.exclusions = exclusions
        self.skippedEntries = skippedEntries
        self.entries = entries
        self.totalBytes = totalBytes
        self.completeness = completeness
        self.manifestReceipt = manifestReceipt
        self.integrityEvidence = integrityEvidence
    }

    public func validate(for restore: RestoreRequest) throws {
        guard completeness == .complete,
              restore.backup.id == id,
              restore.backup.installedApplicationID == installedApplicationID,
              restore.backup.installedKey == installedKey,
              restore.backup.originalBundleID == originalBundleID,
              restore.scope == scope else {
            throw BackupContractFailure.stale(restore.operation, scope: restore.scope)
        }
    }

    public var description: String { "BackupManifest(<redacted>)" }
    public var debugDescription: String { description }
}

/// Frozen restore request. Applying it is an external mutation and may require reconciliation.
public struct RestoreRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let backup: BackupManifest
    public let target: InstalledApplicationExpectation
    public let selection: SelectionContext
    public let operation: OperationIdentity
    public let planVersion: OperationPlanVersion
    public let helperNonce: UUID
    public let expectedTransferRootID: UUID

    public var scope: Scope { selection.scope }
    public var generations: ContextGenerations { selection.generations }
    public var deadline: MonotonicDeadline { selection.deadline }
    public var owner: OperationOwner { .backups }
    public let requiresReconciliationOnUncertainEffect = true

    public init(
        backup: BackupManifest,
        target: InstalledApplicationExpectation,
        selection: SelectionContext,
        operation: OperationIdentity,
        planVersion: OperationPlanVersion,
        helperNonce: UUID,
        expectedTransferRootID: UUID,
        issuedAt now: MonotonicInstant
    ) throws {
        guard backup.completeness == .complete,
              target.installedApplicationID == backup.installedApplicationID,
              target.key == backup.installedKey,
              target.originalMainBundleID == backup.originalBundleID,
              target.key.deviceID == selection.scope.deviceID,
              selection.scope == backup.scope,
              selection.selectedApplications.count == 1,
              selection.selectedApplications.contains(.installed(
                  id: target.installedApplicationID,
                  key: target.key,
                  revision: target.revision
              )),
              selection.expectedInstalledRevisions.count == 1,
              selection.expectedInstalledRevisions.contains(where: {
                  $0.installedApplicationID == target.installedApplicationID
                      && $0.key == target.key
                      && $0.revision == target.revision
              }),
              planVersion.revision > 0,
              operation.operationID.rawValue != operation.parentOperationID?.rawValue else {
            throw BackupContractFailure.stale(operation, scope: selection.scope)
        }
        if Task.isCancelled { throw BackupContractFailure.cancelled(operation, scope: selection.scope) }
        guard !selection.deadline.isExpired(at: now) else { throw BackupContractFailure.expired(operation, scope: selection.scope) }
        self.backup = backup
        self.target = target
        self.selection = selection
        self.operation = operation
        self.planVersion = planVersion
        self.helperNonce = helperNonce
        self.expectedTransferRootID = expectedTransferRootID
    }

    public func validate(
        currentScope: Scope,
        currentSelections: [ApplicationSelection],
        currentConfigurationRevision: ConfigurationRevision,
        currentGenerations: ContextGenerations,
        currentInstalledRevisions: [InstalledAppID: InstalledApplicationRevision],
        at now: MonotonicInstant
    ) throws {
        try selection.validate(
            currentScope: currentScope,
            currentSelections: currentSelections,
            currentConfigurationRevision: currentConfigurationRevision,
            currentGenerations: currentGenerations,
            currentInstalledRevisions: currentInstalledRevisions,
            at: now
        )
        try backup.validate(for: self)
    }

    public var description: String { "RestoreRequest(<redacted>)" }
    public var debugDescription: String { description }
}

public enum BackupResultDisposition: String, CaseIterable, Hashable, Sendable {
    case confirmed
    case incomplete
    case partial
    case unknown
    case cancelled
    case failed
}

/// M12 result projection over the shared reducer outcome and evidence. It never upgrades a helper
/// acknowledgement or partial copy into confirmed success.
public struct BackupOperationResult: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let kind: BackupOperationKind
    public let disposition: BackupResultDisposition
    public let state: OperationState
    public let effectCertainty: EffectCertainty
    public let manifest: BackupManifest?
    public let recoveryPlan: RecoveryPlan?
    public let lastGoodBackup: BackupManifest?
    public let preservedOriginalPayload: ArtifactRef

    public init(
        plan: BackupPlan,
        disposition: BackupResultDisposition,
        state: OperationState,
        effectCertainty: EffectCertainty,
        manifest: BackupManifest? = nil,
        recoveryPlan: RecoveryPlan? = nil
    ) throws {
        let matchesManifest = manifest.map {
            $0.operation == plan.operation
                && $0.scope == plan.scope
                && $0.generations == plan.generations
                && $0.installedApplicationID == plan.target.installedApplicationID
                && $0.installedKey == plan.target.key
                && $0.originalPayload == plan.originalPayload
        } ?? true
        let matchesRecovery = recoveryPlan.map {
            $0.owner == .backups
                && $0.operationID == plan.operation.operationID
                && $0.attemptID == plan.operation.attemptID
                && $0.scope == plan.scope
                && $0.generations == plan.generations
                && $0.planVersion == plan.planVersion
                && $0.effectCertainty == effectCertainty
                && !$0.effectIDs.isEmpty
        } ?? false
        guard matchesManifest else { throw BackupContractFailure.stale(plan.operation, scope: plan.scope) }

        switch disposition {
        case .confirmed:
            guard state == .succeeded, effectCertainty == .confirmed,
                  manifest?.completeness == .complete, recoveryPlan == nil else {
                throw BackupContractFailure.invalid(plan.operation, scope: plan.scope)
            }
        case .incomplete:
            guard state == .recoveryRequired, effectCertainty == .partial,
                  manifest?.completeness == .incomplete, matchesRecovery,
                  recoveryPlan?.action == .reconcileEffects else {
                throw BackupContractFailure.invalid(plan.operation, scope: plan.scope)
            }
        case .partial:
            guard state == .recoveryRequired, effectCertainty == .partial,
                  matchesRecovery, recoveryPlan?.action == .reconcileEffects else {
                throw BackupContractFailure.invalid(plan.operation, scope: plan.scope)
            }
        case .unknown:
            guard state == .recoveryRequired, effectCertainty == .unknown,
                  matchesRecovery, recoveryPlan?.action == .reconcileEffects else {
                throw BackupContractFailure.uncertain(plan.operation, scope: plan.scope)
            }
        case .cancelled:
            guard state == .cancelled, effectCertainty == .cancelled, recoveryPlan == nil else {
                throw BackupContractFailure.invalid(plan.operation, scope: plan.scope)
            }
        case .failed:
            guard state == .failed, effectCertainty == .unavailable, recoveryPlan == nil else {
                throw BackupContractFailure.invalid(plan.operation, scope: plan.scope)
            }
        }
        self.operation = plan.operation
        self.kind = plan.request.kind
        self.disposition = disposition
        self.state = state
        self.effectCertainty = effectCertainty
        self.manifest = manifest
        self.recoveryPlan = recoveryPlan
        self.lastGoodBackup = plan.lastGoodBackup
        self.preservedOriginalPayload = plan.originalPayload
    }

    public var description: String { "BackupOperationResult(<redacted>)" }
    public var debugDescription: String { description }
}

/// The accepted shared M12 port. Observation operations come from OperationObservationPort once.
public protocol BackupsPort: OperationObservationPort {
    func plan(_ request: BackupRequest, context: SelectionContext) async throws -> BackupPlan
    func submit(_ plan: BackupPlan, idempotencyKey: RequestID) async throws -> OperationHandle
    func acceptHelper(_ response: HelperResponse) async throws -> HelperReceipt
    func inspect(_ backup: BackupID) async throws -> BackupManifest
    func restore(_ request: RestoreRequest, idempotencyKey: RequestID) async throws -> OperationHandle
    func importAccount(_ input: ProtectedTransferInput) async throws -> AccountTransferCandidate
    func delete(_ id: BackupID, authorization: DeleteAuthorization) async throws
}
