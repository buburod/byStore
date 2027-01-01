import Foundation

private enum AppManagementContractFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .application,
        phase: FailurePhase = .validating,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        operationID: OperationID? = nil,
        attemptID: AttemptID? = nil,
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
            operationID: operationID,
            attemptID: attemptID,
            scope: scope
        )
    }

    static func invalid(_ scope: Scope? = nil, operationID: OperationID? = nil, attemptID: AttemptID? = nil) -> Failure {
        make(.invalidInput, operationID: operationID, attemptID: attemptID, scope: scope)
    }

    static func stale(_ scope: Scope? = nil, operationID: OperationID? = nil, attemptID: AttemptID? = nil) -> Failure {
        make(
            .staleGeneration,
            domain: .authorization,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operationID: operationID,
            attemptID: attemptID,
            scope: scope
        )
    }

    static func expired(_ scope: Scope? = nil, operationID: OperationID? = nil, attemptID: AttemptID? = nil) -> Failure {
        make(
            .deadlineExceeded,
            domain: .cancellation,
            retry: .afterReconciliation,
            recovery: .reconcileEffect,
            operationID: operationID,
            attemptID: attemptID,
            scope: scope
        )
    }

    static func cancelled(_ scope: Scope? = nil, operationID: OperationID? = nil, attemptID: AttemptID? = nil) -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            certainty: .cancelled,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operationID: operationID,
            attemptID: attemptID,
            scope: scope
        )
    }
}

private func appManagementTextIsValid(_ value: String, maximumUTF8Count: Int) -> Bool {
    !value.isEmpty
        && value.utf8.count <= maximumUTF8Count
        && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
}

private func appManagementBundleIDIsValid(_ value: String) -> Bool {
    let components = value.split(separator: ".", omittingEmptySubsequences: false)
    return appManagementTextIsValid(value, maximumUTF8Count: 255)
        && components.count >= 2
        && components.allSatisfy { component in
            !component.isEmpty && component.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    || $0 == 45 || $0 == 95
            }
        }
}

private func appManagementDateIsValid(_ value: Date) -> Bool {
    value.timeIntervalSince1970.isFinite
}

private func sameAppManagementAuthority(_ lhs: Scope, _ rhs: Scope) -> Bool {
    lhs.installationID == rhs.installationID
        && lhs.accountID == rhs.accountID
        && lhs.teamID == rhs.teamID
        && lhs.deviceID == rhs.deviceID
}

/// Positive, owner-controlled revision for the unique installed slot in ENT-16.
public struct InstalledApplicationRevision: Hashable, Sendable, Comparable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) throws {
        guard rawValue > 0 else { throw AppManagementContractFailure.invalid() }
        self.rawValue = rawValue
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// A stable selected identity. Installed selections carry the revision observed by the UI;
/// catalog and imported selections carry the exact source/release or immutable artifact identity.
public enum ApplicationSelection: Hashable, Sendable {
    case installed(id: InstalledAppID, key: InstalledApplicationKey, revision: InstalledApplicationRevision)
    case catalog(key: SourceApplicationKey, releaseID: ReleaseID?)
    case imported(artifactID: ArtifactID, manifestID: ManifestID?, originalBundleID: OriginalBundleID)

    public var installedIdentity: (id: InstalledAppID, key: InstalledApplicationKey, revision: InstalledApplicationRevision)? {
        guard case .installed(let id, let key, let revision) = self else { return nil }
        return (id, key, revision)
    }

    public var sourceApplicationKey: SourceApplicationKey? {
        guard case .catalog(let key, _) = self else { return nil }
        return key
    }
}

/// Immutable selection shared by AppManagement and Backups. It contains IDs and revisions only;
/// live views, sessions, native handles, file paths and secrets remain in their owning adapters.
public struct SelectionContext: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumSelections = 100

    public let scope: Scope
    public let selectedApplications: [ApplicationSelection]
    public let configurationRevision: ConfigurationRevision
    public let generations: ContextGenerations
    public let expectedInstalledRevisions: [InstalledApplicationRevisionBinding]
    public let interactionPolicy: InteractionPolicy
    public let deadline: MonotonicDeadline

    public init(
        scope: Scope,
        selectedApplications: [ApplicationSelection],
        configurationRevision: ConfigurationRevision,
        generations: ContextGenerations,
        interactionPolicy: InteractionPolicy,
        deadline: MonotonicDeadline,
        expectedInstalledRevisions suppliedInstalledRevisions: [InstalledApplicationRevisionBinding]? = nil
    ) throws {
        guard !selectedApplications.isEmpty,
              selectedApplications.count <= Self.maximumSelections,
              Set(selectedApplications).count == selectedApplications.count,
              let deviceID = scope.deviceID,
              generations.device != nil,
              scope.accountID == nil || generations.account != nil,
              scope.teamID == nil || generations.team != nil,
              selectedApplications.allSatisfy({ selection in
                  switch selection {
                  case .installed(_, let key, _):
                      key.deviceID == deviceID
                  case .catalog:
                      true
                  case .imported:
                      true
                  }
              }) else {
            throw AppManagementContractFailure.invalid(scope)
        }

        let selectedInstalledBindings = selectedApplications.compactMap { selection -> InstalledApplicationRevisionBinding? in
            guard let installed = selection.installedIdentity else { return nil }
            return InstalledApplicationRevisionBinding(
                installedApplicationID: installed.id,
                key: installed.key,
                revision: installed.revision
            )
        }
        let installedBindings = suppliedInstalledRevisions ?? selectedInstalledBindings
        guard installedBindings.count <= Self.maximumSelections,
              Set(installedBindings.map(\.installedApplicationID)).count == installedBindings.count,
              installedBindings.allSatisfy({ $0.key.deviceID == deviceID }),
              selectedInstalledBindings.allSatisfy({ installedBindings.contains($0) }) else {
            throw AppManagementContractFailure.invalid(scope)
        }

        if selectedApplications.count == 1 {
            switch selectedApplications[0] {
            case .installed(_, let key, _):
                guard scope.appID == .installed(key) else { throw AppManagementContractFailure.stale(scope) }
            case .catalog(let key, _):
                // ENT-14 identifies the selected source. ENT-16 identifies the
                // installation destination. WF-15 must retain both identities;
                // a new slot has no invented installed ID or observed revision.
                if case .installed = scope.appID {
                    guard scope.sourceID == nil else { throw AppManagementContractFailure.stale(scope) }
                } else {
                    guard scope.appID == .catalog(key) else { throw AppManagementContractFailure.stale(scope) }
                }
            case .imported:
                if case .installed = scope.appID { break }
                guard scope.appID == nil else { throw AppManagementContractFailure.stale(scope) }
            }
        } else if scope.appID != nil {
            throw AppManagementContractFailure.invalid(scope)
        }

        let catalogKeys = selectedApplications.compactMap(\.sourceApplicationKey)
        if let sourceID = scope.sourceID, !catalogKeys.isEmpty {
            guard catalogKeys.allSatisfy({ $0.sourceID == sourceID }) else {
                throw AppManagementContractFailure.stale(scope)
            }
        }

        self.scope = scope
        self.selectedApplications = selectedApplications
        self.configurationRevision = configurationRevision
        self.generations = generations
        expectedInstalledRevisions = installedBindings
        self.interactionPolicy = interactionPolicy
        self.deadline = deadline
    }

    /// Rechecks the live owner state after every suspension point before an effect is admitted.
    public func validate(
        currentScope: Scope,
        currentSelections: [ApplicationSelection],
        currentConfigurationRevision: ConfigurationRevision,
        currentGenerations: ContextGenerations,
        currentInstalledRevisions: [InstalledAppID: InstalledApplicationRevision],
        at now: MonotonicInstant
    ) throws {
        if Task.isCancelled {
            throw AppManagementContractFailure.cancelled(scope, operationID: nil)
        }
        guard !deadline.isExpired(at: now) else { throw AppManagementContractFailure.expired(scope) }
        guard currentScope == scope,
              currentSelections.count == selectedApplications.count,
              Set(currentSelections) == Set(selectedApplications),
              currentConfigurationRevision == configurationRevision,
              currentGenerations == generations else {
            throw AppManagementContractFailure.stale(scope)
        }
        for binding in expectedInstalledRevisions {
            guard currentInstalledRevisions[binding.installedApplicationID] == binding.revision else {
                throw AppManagementContractFailure.stale(scope)
            }
        }
    }

    public var description: String { "SelectionContext(<redacted>)" }
    public var debugDescription: String { description }
}

public struct InstalledApplicationRevisionBinding: Hashable, Sendable {
    public let installedApplicationID: InstalledAppID
    public let key: InstalledApplicationKey
    public let revision: InstalledApplicationRevision

    public init(
        installedApplicationID: InstalledAppID,
        key: InstalledApplicationKey,
        revision: InstalledApplicationRevision
    ) {
        self.installedApplicationID = installedApplicationID
        self.key = key
        self.revision = revision
    }
}

public enum AppCommand: Hashable, Sendable {
    case install
    case reinstall
    case update
    case selfUpdate
    case profileRefresh(trigger: TriggerID)
    case fullResign
    case remove
    case installHelper
    case reinstallOriginal

    public var operationKind: OperationKind {
        switch self {
        case .install, .installHelper: .install
        case .reinstall, .reinstallOriginal: .reinstall
        case .update: .update
        case .selfUpdate: .selfUpdate
        case .profileRefresh: .profileRefresh
        case .fullResign: .fullResign
        case .remove: .remove
        }
    }

    fileprivate var requiredCapabilities: AppCapabilityRequirements {
        switch self {
        case .install, .reinstall, .update, .selfUpdate, .fullResign, .installHelper, .reinstallOriginal:
            AppCapabilityRequirements(
                allOf: [.artifactTransfer, .installedAppQuery],
                oneOf: [.ipaInstall, .bundleInstall]
            )
        case .profileRefresh:
            AppCapabilityRequirements(allOf: [.profileList, .profileInstall])
        case .remove:
            AppCapabilityRequirements(allOf: [.appRemove, .installedAppQuery])
        }
    }
}

/// Expresses exact capabilities plus any accepted alternative without weakening qualification.
public struct AppCapabilityRequirements: Hashable, Sendable {
    public let allOf: Set<DeviceCapability>
    public let oneOf: Set<DeviceCapability>

    public init(allOf: Set<DeviceCapability>, oneOf: Set<DeviceCapability> = []) {
        self.allOf = allOf
        self.oneOf = oneOf
    }
}

public struct InstalledSignerReference: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identityID: IdentityID
    public let signingKey: SigningIdentityKey

    public init(identityID: IdentityID, signingKey: SigningIdentityKey) {
        self.identityID = identityID
        self.signingKey = signingKey
    }

    public var description: String { "InstalledSignerReference(<protected reference>)" }
    public var debugDescription: String { description }
}

public enum InstalledBundleKind: String, CaseIterable, Hashable, Sendable {
    case mainApplication
    case appExtension
}

public struct InstalledExtensionRecord: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let path: BundleRelativePath
    public let parentPath: BundleRelativePath
    public let originalBundleID: OriginalBundleID
    public let effectiveBundleID: EffectiveBundleID
    public let profileID: ProfileID?
    public let appGroups: [AccountTeamResourceKey]
    public let version: String?

    public init(
        path: BundleRelativePath,
        parentPath: BundleRelativePath,
        originalBundleID: OriginalBundleID,
        effectiveBundleID: EffectiveBundleID,
        profileID: ProfileID? = nil,
        appGroups: [AccountTeamResourceKey] = [],
        version: String? = nil
    ) throws {
        guard path.rawValue.hasPrefix(parentPath.rawValue + "/PlugIns/"),
              path.rawValue.hasSuffix(".appex"),
              appManagementBundleIDIsValid(originalBundleID.rawValue),
              appManagementBundleIDIsValid(effectiveBundleID.rawValue),
              version.map({ appManagementTextIsValid($0, maximumUTF8Count: 128) }) ?? true,
              appGroups.count <= 128,
              Set(appGroups).count == appGroups.count,
              appGroups.allSatisfy({ $0.kind == .appGroup }) else {
            throw AppManagementContractFailure.invalid()
        }
        self.path = path
        self.parentPath = parentPath
        self.originalBundleID = originalBundleID
        self.effectiveBundleID = effectiveBundleID
        self.profileID = profileID
        self.appGroups = appGroups.sorted { $0.resourceID.rawValue < $1.resourceID.rawValue }
        self.version = version
    }

    public var description: String { "InstalledExtensionRecord(<redacted>)" }
    public var debugDescription: String { description }
}

public struct InstalledApplicationExpectation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let installedApplicationID: InstalledAppID
    public let key: InstalledApplicationKey
    public let revision: InstalledApplicationRevision
    public let originalMainBundleID: OriginalBundleID
    public let signer: InstalledSignerReference?
    public let extensionBundleIDs: [EffectiveBundleID]

    public init(
        installedApplicationID: InstalledAppID,
        key: InstalledApplicationKey,
        revision: InstalledApplicationRevision,
        originalMainBundleID: OriginalBundleID,
        signer: InstalledSignerReference?,
        extensionBundleIDs: [EffectiveBundleID]
    ) throws {
        guard appManagementBundleIDIsValid(originalMainBundleID.rawValue),
              extensionBundleIDs.count <= 256,
              Set(extensionBundleIDs).count == extensionBundleIDs.count,
              extensionBundleIDs.allSatisfy({ appManagementBundleIDIsValid($0.rawValue) }) else {
            throw AppManagementContractFailure.invalid()
        }
        self.installedApplicationID = installedApplicationID
        self.key = key
        self.revision = revision
        self.originalMainBundleID = originalMainBundleID
        self.signer = signer
        self.extensionBundleIDs = extensionBundleIDs.sorted { $0.rawValue < $1.rawValue }
    }

    public var description: String { "InstalledApplicationExpectation(<redacted>)" }
    public var debugDescription: String { description }
}

/// ENT-16 owner record. The natural OS slot is `(DeviceID, effective main bundle ID)`; all other
/// identities remain explicit bindings and history. It contains references and bounded metadata,
/// never executable bytes, certificates, keys or native/framework objects.
public struct InstalledApplicationRecord: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumExtensions = 256
    public static let maximumProfiles = 257

    public let installedApplicationID: InstalledAppID
    public let key: InstalledApplicationKey
    public let revision: InstalledApplicationRevision
    public let scope: Scope
    public let mainBundlePath: BundleRelativePath
    public let originalMainBundleID: OriginalBundleID
    public let extensions: [InstalledExtensionRecord]
    public let appGroups: [AccountTeamResourceKey]
    public let releaseID: ReleaseID?
    public let artifactID: ArtifactID?
    public let manifestID: ManifestID?
    public let signer: InstalledSignerReference?
    public let profileBindings: [InstalledProfileBinding]
    public let version: String
    public let build: String?
    public let installedAt: Date
    public let lastRefreshAt: Date?
    public let expiresAt: Date?
    public let activity: InstalledApplicationActivity
    public let evidence: RedactedEvidence

    public init(
        installedApplicationID: InstalledAppID,
        key: InstalledApplicationKey,
        revision: InstalledApplicationRevision,
        scope: Scope,
        mainBundlePath: BundleRelativePath,
        originalMainBundleID: OriginalBundleID,
        extensions: [InstalledExtensionRecord],
        appGroups: [AccountTeamResourceKey] = [],
        releaseID: ReleaseID? = nil,
        artifactID: ArtifactID? = nil,
        manifestID: ManifestID? = nil,
        signer: InstalledSignerReference? = nil,
        profileBindings: [InstalledProfileBinding],
        version: String,
        build: String? = nil,
        installedAt: Date,
        lastRefreshAt: Date? = nil,
        expiresAt: Date? = nil,
        activity: InstalledApplicationActivity,
        evidence: RedactedEvidence
    ) throws {
        let profilePaths = profileBindings.map { $0.target.path }
        let accountTeam = scope.accountID.flatMap { account in
            scope.teamID.map { AccountTeamKey(accountID: account, appleTeamID: $0) }
        }
        func hasExactProfileTarget(_ binding: InstalledProfileBinding) -> Bool {
            if case .installed(let scopedApplication) = binding.scope.scope.appID, scopedApplication != key {
                return false
            }
            let target = binding.target
            switch target.kind {
            case .application:
                return target.path == mainBundlePath && target.originalBundleID == originalMainBundleID
                    && target.effectiveBundleID == key.effectiveBundleID
            case .appExtension:
                guard let installed = extensions.first(where: { $0.path == target.path }) else { return false }
                return target.parentPath == installed.parentPath && target.originalBundleID == installed.originalBundleID
                    && target.effectiveBundleID == installed.effectiveBundleID
                    && (installed.profileID.map { $0 == binding.profileID } ?? true)
            }
        }
        guard key.deviceID == scope.deviceID,
              scope.appID == .installed(key),
              appManagementBundleIDIsValid(key.effectiveBundleID.rawValue),
              appGroups.count <= 128,
              Set(appGroups).count == appGroups.count,
              appGroups.allSatisfy({ $0.kind == .appGroup && $0.accountTeam == accountTeam }),
              mainBundlePath.rawValue.hasSuffix(".app"),
              appManagementBundleIDIsValid(originalMainBundleID.rawValue),
              appManagementTextIsValid(version, maximumUTF8Count: 128),
              build.map({ appManagementTextIsValid($0, maximumUTF8Count: 128) }) ?? true,
              appManagementDateIsValid(installedAt),
              lastRefreshAt.map(appManagementDateIsValid) ?? true,
              expiresAt.map(appManagementDateIsValid) ?? true,
              extensions.count <= Self.maximumExtensions,
              Set(extensions.map(\.effectiveBundleID)).count == extensions.count,
              Set(extensions.map(\.path)).count == extensions.count,
              extensions.allSatisfy({
                  $0.parentPath == mainBundlePath
                      && ($0.appGroups.isEmpty || $0.appGroups.allSatisfy({ $0.accountTeam == accountTeam }))
              }),
              profileBindings.count <= Self.maximumProfiles,
              Set(profilePaths).count == profilePaths.count,
              profileBindings.allSatisfy({
                  hasExactProfileTarget($0)
                      && $0.application == key
                      && $0.scope.scope.installationID == scope.installationID
                      && $0.scope.scope.accountID == scope.accountID
                      && $0.scope.scope.teamID == scope.teamID
                      && $0.scope.scope.deviceID == key.deviceID
              }),
              signer.map({ $0.signingKey.accountTeam == accountTeam }) ?? true,
              (manifestID == nil) == (artifactID == nil) else {
            throw AppManagementContractFailure.invalid(scope)
        }
        self.installedApplicationID = installedApplicationID
        self.key = key
        self.revision = revision
        self.scope = scope
        self.mainBundlePath = mainBundlePath
        self.originalMainBundleID = originalMainBundleID
        self.extensions = extensions.sorted { $0.path.rawValue < $1.path.rawValue }
        self.appGroups = appGroups.sorted { $0.resourceID.rawValue < $1.resourceID.rawValue }
        self.releaseID = releaseID
        self.artifactID = artifactID
        self.manifestID = manifestID
        self.signer = signer
        self.profileBindings = profileBindings.sorted { $0.target.path.rawValue < $1.target.path.rawValue }
        self.version = version
        self.build = build
        self.installedAt = installedAt
        self.lastRefreshAt = lastRefreshAt
        self.expiresAt = expiresAt
        self.activity = activity
        self.evidence = evidence
    }

    public var description: String { "InstalledApplicationRecord(<redacted>)" }
    public var debugDescription: String { description }
}

public enum InstalledApplicationActivity: String, CaseIterable, Hashable, Sendable {
    case active
    case inactive
    case missing
    case tombstone
}

public enum InstalledApplicationPresence: String, CaseIterable, Hashable, Sendable {
    case present
    case absent
    case partial
    case unknown
}

/// Readback envelope that preserves last-good metadata when device state is absent or uncertain.
public struct AppInstalledStateSnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operationID: OperationID
    public let scope: Scope
    public let generations: ContextGenerations
    public let key: InstalledApplicationKey
    public let presence: InstalledApplicationPresence
    public let currentRecord: InstalledApplicationRecord?
    public let lastKnownGoodRecord: InstalledApplicationRecord?
    public let observedAt: Date
    public let evidence: RedactedEvidence

    public init(
        operationID: OperationID,
        scope: Scope,
        generations: ContextGenerations,
        key: InstalledApplicationKey,
        presence: InstalledApplicationPresence,
        currentRecord: InstalledApplicationRecord?,
        lastKnownGoodRecord: InstalledApplicationRecord?,
        observedAt: Date,
        evidence: RedactedEvidence
    ) throws {
        guard key.deviceID == scope.deviceID,
              generations.device != nil,
              appManagementDateIsValid(observedAt),
              currentRecord.map({ $0.key == key && sameAppManagementAuthority($0.scope, scope) && presence == .present }) ?? true,
              lastKnownGoodRecord.map({ $0.key == key && sameAppManagementAuthority($0.scope, scope) }) ?? true,
              !(presence == .present && currentRecord == nil),
              !(presence != .present && currentRecord != nil),
              currentRecord == nil || lastKnownGoodRecord == nil
                  || currentRecord.map({ current in
                      lastKnownGoodRecord.map({ current.revision >= $0.revision }) ?? true
                  }) == true else {
            throw AppManagementContractFailure.invalid(scope, operationID: operationID)
        }
        self.operationID = operationID
        self.scope = scope
        self.generations = generations
        self.key = key
        self.presence = presence
        self.currentRecord = currentRecord
        self.lastKnownGoodRecord = lastKnownGoodRecord
        self.observedAt = observedAt
        self.evidence = evidence
    }

    public var description: String { "AppInstalledStateSnapshot(<redacted>)" }
    public var debugDescription: String { description }
}

/// A user decision captured by prepare and revalidated/consumed by the owner before submit.
public struct AppDecisionApproval: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let request: DecisionRequest
    public let answer: DecisionAnswer

    public init(request: DecisionRequest, answer: DecisionAnswer) throws {
        guard request.id == answer.requestID,
              request.operationID == answer.operationID,
              request.attemptID == answer.attemptID,
              request.generations == answer.generations,
              request.choices.contains(answer.choice) else {
            throw AppManagementContractFailure.stale(operationID: request.operationID, attemptID: request.attemptID)
        }
        self.request = request
        self.answer = answer
    }

    public func validate(
        context: SelectionContext,
        operationID: OperationID,
        attemptID: AttemptID,
        consumedDecisionIDs: Set<DecisionID>,
        at now: MonotonicInstant
    ) throws -> DecisionChoice {
        if Task.isCancelled {
            throw AppManagementContractFailure.cancelled(context.scope, operationID: operationID, attemptID: attemptID)
        }
        let validation = DecisionValidationContext(
            operationID: operationID,
            attemptID: attemptID,
            generations: context.generations,
            consumedRequestIDs: consumedDecisionIDs
        )
        do {
            return try request.validate(answer, in: validation, at: now)
        } catch DecisionValidationError.expired {
            throw AppManagementContractFailure.expired(context.scope, operationID: operationID, attemptID: attemptID)
        } catch DecisionValidationError.generationMismatch,
                DecisionValidationError.attemptMismatch,
                DecisionValidationError.operationMismatch {
            throw AppManagementContractFailure.stale(context.scope, operationID: operationID, attemptID: attemptID)
        } catch {
            throw AppManagementContractFailure.invalid(context.scope, operationID: operationID, attemptID: attemptID)
        }
    }

    public var description: String { "AppDecisionApproval(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable M11 submission plan. The owner still revalidates live scope, revisions, capabilities
/// and one-use approvals before admission; possession of this DTO is not authority.
public struct AppPlan: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumCapabilitySnapshots = 64
    public static let maximumExpectedApplications = SelectionContext.maximumSelections
    public static let maximumApprovals = 64

    public let command: AppCommand
    public let selection: SelectionContext
    public let operationPlan: OperationPlan
    public let attemptID: AttemptID
    public let expectedInstalledApplications: [InstalledApplicationExpectation]
    public let capabilityRequirements: AppCapabilityRequirements
    public let capabilitySnapshots: [CapabilitySnapshot]
    public let acquisition: AcquisitionSpec?
    public let inputArtifact: ArtifactRef?
    public let manifest: BundleManifest?
    public let verification: VerificationReport?
    public let signingPlan: SigningPlan?
    public let signingArtifact: SigningArtifact?
    public let provisionPlan: ProvisionPlan?
    public let profileSet: ProfileSet?
    public let profileValidation: ProfileValidation?
    public let approvals: [AppDecisionApproval]

    public var operationID: OperationID { operationPlan.operationID }
    public var identity: OperationIdentity {
        OperationIdentity(
            operationID: operationID,
            attemptID: attemptID,
            parentOperationID: operationPlan.parentOperationID,
            requestID: operationPlan.requestID
        )
    }

    public init(
        command: AppCommand,
        selection: SelectionContext,
        operationPlan: OperationPlan,
        attemptID: AttemptID,
        expectedInstalledApplications: [InstalledApplicationExpectation],
        capabilitySnapshots: [CapabilitySnapshot],
        acquisition: AcquisitionSpec? = nil,
        inputArtifact: ArtifactRef? = nil,
        manifest: BundleManifest? = nil,
        verification: VerificationReport? = nil,
        signingPlan: SigningPlan? = nil,
        signingArtifact: SigningArtifact? = nil,
        provisionPlan: ProvisionPlan? = nil,
        profileSet: ProfileSet? = nil,
        profileValidation: ProfileValidation? = nil,
        approvals: [AppDecisionApproval] = [],
        issuedAt now: MonotonicInstant
    ) throws {
        let scope = selection.scope
        let operationID = operationPlan.operationID
        guard !Task.isCancelled else {
            throw AppManagementContractFailure.cancelled(scope, operationID: operationID, attemptID: attemptID)
        }
        guard !selection.deadline.isExpired(at: now), !operationPlan.deadline.isExpired(at: now) else {
            throw AppManagementContractFailure.expired(scope, operationID: operationID, attemptID: attemptID)
        }
        guard operationPlan.kind == command.operationKind,
              operationPlan.context.scope == scope,
              operationPlan.context.configurationRevision == selection.configurationRevision,
              operationPlan.context.generations == selection.generations,
              operationPlan.context.interactionPolicy == selection.interactionPolicy,
              operationPlan.deadline == selection.deadline,
              OperationOwner.owner(for: operationPlan.kind) == .appManagement,
              expectedInstalledApplications.count <= Self.maximumExpectedApplications,
              Set(expectedInstalledApplications.map(\.installedApplicationID)).count == expectedInstalledApplications.count,
              capabilitySnapshots.count <= Self.maximumCapabilitySnapshots,
              Set(capabilitySnapshots.map(\.capability)).count == capabilitySnapshots.count,
              approvals.count <= Self.maximumApprovals,
              Set(approvals.map(\.request.id)).count == approvals.count else {
            throw AppManagementContractFailure.invalid(scope, operationID: operationID, attemptID: attemptID)
        }

        for selectionItem in selection.selectedApplications {
            guard let selectedInstalled = selectionItem.installedIdentity else { continue }
            guard expectedInstalledApplications.contains(where: {
                $0.installedApplicationID == selectedInstalled.id
                    && $0.key == selectedInstalled.key
                    && $0.revision == selectedInstalled.revision
            }) else {
                throw AppManagementContractFailure.stale(scope, operationID: operationID, attemptID: attemptID)
            }
        }
        guard expectedInstalledApplications.allSatisfy({ $0.key.deviceID == scope.deviceID }) else {
            throw AppManagementContractFailure.stale(scope, operationID: operationID, attemptID: attemptID)
        }
        let appPlanRevisionBindings = Set(expectedInstalledApplications.map {
            InstalledApplicationRevisionBinding(
                installedApplicationID: $0.installedApplicationID,
                key: $0.key,
                revision: $0.revision
            )
        })
        guard appPlanRevisionBindings == Set(selection.expectedInstalledRevisions) else {
            throw AppManagementContractFailure.stale(scope, operationID: operationID, attemptID: attemptID)
        }
        switch command {
        case .install, .reinstall, .update, .selfUpdate, .fullResign, .installHelper, .reinstallOriginal:
            guard inputArtifact != nil,
                  manifest != nil,
                  provisionPlan != nil else {
                throw AppManagementContractFailure.invalid(scope, operationID: operationID, attemptID: attemptID)
            }
            if command != .install, expectedInstalledApplications.isEmpty {
                throw AppManagementContractFailure.invalid(scope, operationID: operationID, attemptID: attemptID)
            }
        case .profileRefresh:
            guard !expectedInstalledApplications.isEmpty,
                  provisionPlan != nil,
                  inputArtifact == nil,
                  manifest == nil,
                  verification == nil,
                  signingPlan == nil,
                  signingArtifact == nil else {
                throw AppManagementContractFailure.invalid(scope, operationID: operationID, attemptID: attemptID)
            }
        case .remove:
            guard !expectedInstalledApplications.isEmpty,
                  acquisition == nil,
                  inputArtifact == nil,
                  manifest == nil,
                  verification == nil,
                  signingPlan == nil,
                  signingArtifact == nil,
                  provisionPlan == nil,
                  profileSet == nil,
                  profileValidation == nil else {
                throw AppManagementContractFailure.invalid(scope, operationID: operationID, attemptID: attemptID)
            }
        }

        let requirements = command.requiredCapabilities
        let capabilities = Dictionary(uniqueKeysWithValues: capabilitySnapshots.map { ($0.capability, $0) })
        guard let deviceID = scope.deviceID,
              requirements.allOf.isSubset(of: Set(capabilities.keys)),
              (requirements.oneOf.isEmpty || !requirements.oneOf.isDisjoint(with: Set(capabilities.keys))),
              capabilitySnapshots.allSatisfy({ snapshot in
                  snapshot.target == deviceID
                      && snapshot.generations == selection.generations
                      && snapshot.observedAt <= now
                      && now < snapshot.expiresAt
                      && isQualified(snapshot.status)
              }) else {
            throw AppManagementContractFailure.invalid(scope, operationID: operationID, attemptID: attemptID)
        }

        let operationIdentity = OperationIdentity(
            operationID: operationID,
            attemptID: attemptID,
            parentOperationID: operationPlan.parentOperationID,
            requestID: operationPlan.requestID
        )
        if let acquisition {
            guard acquisition.operation == operationIdentity,
                  acquisition.scope == scope,
                  acquisition.generations == selection.generations,
                  acquisition.deadline == selection.deadline else {
                throw AppManagementContractFailure.stale(scope, operationID: operationID, attemptID: attemptID)
            }
            for selectionItem in selection.selectedApplications {
                if case .catalog(_, let releaseID) = selectionItem, let releaseID {
                    guard acquisition.releaseID == releaseID else {
                        throw AppManagementContractFailure.stale(scope, operationID: operationID, attemptID: attemptID)
                    }
                }
            }
        }
        if let manifest {
            guard let inputArtifact,
                  manifest.artifactID == inputArtifact.id,
                  inputArtifact.manifestID == nil || inputArtifact.manifestID == manifest.id else {
                throw AppManagementContractFailure.stale(scope, operationID: operationID, attemptID: attemptID)
            }
        }
        if case .installed(let destination) = scope.appID,
           selection.selectedApplications.contains(where: {
               switch $0 { case .catalog, .imported: true; case .installed: false }
           }) {
            // M11 freezes a source/file choice into one concrete install target.
            // Selection is not evidence that the slot already exists. The exact
            // inspected original and M07-authorized main target bind the handoff.
            guard selection.selectedApplications.count == 1, let manifest,
                  let main = provisionPlan?.authorization.targets.first(where: { $0.kind == .application }),
                  main.effectiveBundleID == destination.effectiveBundleID,
                  main.originalBundleID == manifest.originalMainBundleID else {
                throw AppManagementContractFailure.stale(scope, operationID: operationID, attemptID: attemptID)
            }
            switch selection.selectedApplications[0] {
            case .catalog(let source, _):
                guard manifest.originalMainBundleID == source.originalBundleID else {
                    throw AppManagementContractFailure.stale(scope, operationID: operationID, attemptID: attemptID)
                }
            case .imported(let artifact, let selectedManifest, let original):
                guard inputArtifact?.id == artifact, manifest.originalMainBundleID == original,
                      selectedManifest == nil || selectedManifest == manifest.id else {
                    throw AppManagementContractFailure.stale(scope, operationID: operationID, attemptID: attemptID)
                }
            case .installed: break
            }
        }
        if let verification {
            guard let inputArtifact,
                  verification.artifactID == inputArtifact.id,
                  verification.manifestID == inputArtifact.manifestID else {
                throw AppManagementContractFailure.stale(scope, operationID: operationID, attemptID: attemptID)
            }
        }
        if let signingPlan {
            guard signingPlan.operation == operationIdentity,
                  signingPlan.context == operationPlan.context,
                  inputArtifact?.id == signingPlan.sourceArtifactID,
                  manifest?.id == signingPlan.manifestID else {
                throw AppManagementContractFailure.stale(scope, operationID: operationID, attemptID: attemptID)
            }
        }
        if let signingArtifact {
            guard signingArtifact.operation == operationIdentity,
                  signingPlan?.artifactPlanDigest == signingArtifact.signingPlanDigest,
                  signingPlan?.sourceArtifactID == signingArtifact.parentArtifactID,
                  signingPlan?.manifestID == signingArtifact.inputManifestID else {
                throw AppManagementContractFailure.stale(scope, operationID: operationID, attemptID: attemptID)
            }
        }
        if let provisionPlan {
            guard provisionPlan.authorization.operation == operationIdentity,
                  sameAppManagementAuthority(provisionPlan.authorization.scope.scope, scope),
                  provisionPlan.authorization.scope.generations == selection.generations,
                  provisionPlan.authorization.deadline == selection.deadline else {
                throw AppManagementContractFailure.stale(scope, operationID: operationID, attemptID: attemptID)
            }
        }
        if let profileSet {
            guard profileSet.operation == operationIdentity,
                  sameAppManagementAuthority(profileSet.scope.scope, scope),
                  profileSet.scope.generations == selection.generations,
                  provisionPlan?.authorization.planRevision == profileSet.planRevision,
                  profileSet.isCompleteEffect else {
                throw AppManagementContractFailure.stale(scope, operationID: operationID, attemptID: attemptID)
            }
        }
        if let profileValidation {
            guard profileValidation.outcome == .authorized,
                  profileValidation.planRevision == profileSet?.planRevision,
                  profileValidation.profileSetRevision == profileSet?.revision else {
                throw AppManagementContractFailure.invalid(scope, operationID: operationID, attemptID: attemptID)
            }
        }
        guard approvals.allSatisfy({
            $0.request.operationID == operationID
                && $0.request.attemptID == attemptID
                && $0.request.generations == selection.generations
                && !$0.request.deadline.isExpired(at: now)
        }) else {
            throw AppManagementContractFailure.stale(scope, operationID: operationID, attemptID: attemptID)
        }

        self.command = command
        self.selection = selection
        self.operationPlan = operationPlan
        self.attemptID = attemptID
        self.expectedInstalledApplications = expectedInstalledApplications
        capabilityRequirements = requirements
        self.capabilitySnapshots = capabilitySnapshots.sorted { $0.capability.rawValue < $1.capability.rawValue }
        self.acquisition = acquisition
        self.inputArtifact = inputArtifact
        self.manifest = manifest
        self.verification = verification
        self.signingPlan = signingPlan
        self.signingArtifact = signingArtifact
        self.provisionPlan = provisionPlan
        self.profileSet = profileSet
        self.profileValidation = profileValidation
        self.approvals = approvals
    }

    public func validate(
        currentScope: Scope,
        currentSelections: [ApplicationSelection],
        currentConfigurationRevision: ConfigurationRevision,
        currentGenerations: ContextGenerations,
        currentInstalledRevisions: [InstalledAppID: InstalledApplicationRevision],
        consumedDecisionIDs: Set<DecisionID>,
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
        guard !operationPlan.deadline.isExpired(at: now) else {
            throw AppManagementContractFailure.expired(selection.scope, operationID: operationID, attemptID: attemptID)
        }
        for approval in approvals {
            _ = try approval.validate(
                context: selection,
                operationID: operationID,
                attemptID: attemptID,
                consumedDecisionIDs: consumedDecisionIDs,
                at: now
            )
        }
        let snapshotsByCapability = Dictionary(uniqueKeysWithValues: capabilitySnapshots.map { ($0.capability, $0) })
        guard capabilityRequirements.allOf.allSatisfy({ snapshotsByCapability[$0].map({ isQualified($0.status) }) == true }),
              capabilityRequirements.oneOf.isEmpty
                  || capabilityRequirements.oneOf.contains(where: { snapshotsByCapability[$0].map({ isQualified($0.status) }) == true }),
              capabilitySnapshots.allSatisfy({ now < $0.expiresAt }) else {
            throw AppManagementContractFailure.stale(selection.scope, operationID: operationID, attemptID: attemptID)
        }
    }

    public var description: String { "AppPlan(<redacted>)" }
    public var debugDescription: String { description }
}

private func isQualified(_ status: CapabilityStatus) -> Bool {
    if case .qualified = status { return true }
    return false
}

/// A scoped outcome assembled from the shared reducer snapshot and independent installed-state
/// readback. The shared reducer/event/receipt types remain the sole operation contract.
public struct AppOperationResult: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumApplicationSnapshots = SelectionContext.maximumSelections
    public static let maximumEffectReceipts = 512

    public let plan: AppPlan
    public let operation: OperationSnapshot
    public let applications: [AppInstalledStateSnapshot]
    public let effectReceipts: [EffectReceipt]

    public var isConfirmedSuccess: Bool {
        guard operation.state == .succeeded,
              operation.completion != nil,
              !operation.hasUnresolvedEffects,
              operation.effectCertainty == .confirmed,
              !applications.isEmpty else { return false }
        let requiredPresence: InstalledApplicationPresence = plan.command == .remove ? .absent : .present
        return applications.allSatisfy {
            $0.presence == requiredPresence
                && ($0.evidence.level == .independentlyObserved || $0.evidence.level == .cryptographicallyVerified)
        }
    }

    public init(
        plan: AppPlan,
        operation: OperationSnapshot,
        applications: [AppInstalledStateSnapshot],
        effectReceipts: [EffectReceipt]
    ) throws {
        guard OperationOwner.owner(for: operation.plan.kind) == .appManagement else {
            throw AppManagementContractFailure.make(.userRejected, domain: .authorization, operationID: operation.operationID, attemptID: operation.attemptID, scope: operation.scope)
        }
        guard operation.plan == plan.operationPlan, operation.attemptID == plan.attemptID else {
            throw AppManagementContractFailure.stale(operation.scope, operationID: operation.operationID, attemptID: operation.attemptID)
        }
        guard applications.count <= Self.maximumApplicationSnapshots,
              Set(applications.map(\.key)).count == applications.count,
              applications.allSatisfy({
                  $0.operationID == operation.operationID
                      && $0.scope == operation.scope
                      && $0.generations == operation.generations
              }),
              effectReceipts.count <= Self.maximumEffectReceipts,
              Set(effectReceipts.map(\.effectID)).count == effectReceipts.count,
              effectReceipts.allSatisfy({
                  $0.operationID == operation.operationID
                      && $0.scope == operation.scope
                      && $0.generations == operation.generations
              }) else {
            throw AppManagementContractFailure.invalid(operation.scope, operationID: operation.operationID, attemptID: operation.attemptID)
        }
        switch plan.command {
        case .remove, .profileRefresh:
            let expectedKeys = Set(plan.expectedInstalledApplications.map(\.key))
            guard Set(applications.map(\.key)) == expectedKeys else {
                throw AppManagementContractFailure.stale(operation.scope, operationID: operation.operationID, attemptID: operation.attemptID)
            }
        default:
            break
        }
        self.plan = plan
        self.operation = operation
        self.applications = applications
        self.effectReceipts = effectReceipts
    }

    public var description: String { "AppOperationResult(<redacted>)" }
    public var debugDescription: String { description }
}

/// M11 public Domain port. Observation and recovery contracts are inherited unchanged.
public protocol AppManagementPort: OperationObservationPort {
    func prepare(_ command: AppCommand, context: SelectionContext) async throws -> AppPlan
    func submit(_ plan: AppPlan, idempotencyKey: RequestID) async throws -> OperationHandle
    /// Admits an M11 child under an M12-owned installed-application lock. Implementations must
    /// forward the capability to M17 admission; they may not fall back to parentOperationID.
    func submit(
        _ plan: AppPlan,
        idempotencyKey: RequestID,
        parentLockCapability: ParentLockCapability
    ) async throws -> OperationHandle
    func recover(_ plan: RecoveryPlan, authorization: RecoveryAuthorization) async throws -> OperationHandle
}

public extension AppManagementPort {
    /// Existing conformers fail closed until they implement the M17 capability handoff.
    func submit(
        _ plan: AppPlan,
        idempotencyKey: RequestID,
        parentLockCapability: ParentLockCapability
    ) async throws -> OperationHandle {
        _ = plan
        _ = idempotencyKey
        _ = parentLockCapability
        throw AppManagementContractFailure.make(.userRejected, domain: .authorization)
    }
}
