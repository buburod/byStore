import Foundation
import ByStoreDomain

struct InstalledAppsContext: Hashable, Sendable, CustomStringConvertible {
    let scope: Scope
    let configurationRevision: ConfigurationRevision
    let generations: ContextGenerations

    init(scope: Scope, configurationRevision: ConfigurationRevision, generations: ContextGenerations) throws {
        guard scope.appID == nil, scope.sourceID == nil, scope.deviceID != nil, generations.device != nil,
              scope.accountID == nil || generations.account != nil,
              scope.teamID == nil || generations.team != nil else { throw InstalledPresentationIssue.invalid }
        self.scope = scope
        self.configurationRevision = configurationRevision
        self.generations = generations
    }

    func contains(_ other: Scope) -> Bool {
        other.installationID == scope.installationID && other.accountID == scope.accountID
            && other.teamID == scope.teamID && other.deviceID == scope.deviceID
    }

    var description: String { "InstalledAppsContext(<redacted>)" }
}

enum InstalledPresentationIssue: Error, Equatable, Sendable {
    case unavailable, invalid, stale, expired, cancelled, declined, storage, offline, partial, unknown

    init(_ error: any Error) {
        if let issue = error as? Self { self = issue; return }
        if error is CancellationError { self = .cancelled; return }
        guard let failure = error as? Failure else { self = .unavailable; return }
        switch failure.code {
        case .invalidInput, .integrityFailure, .invariantViolation: self = .invalid
        case .staleGeneration: self = .stale
        case .deadlineExceeded: self = .expired
        case .cancelled: self = .cancelled
        case .userRejected: self = .declined
        case .persistenceFailure: self = .storage
        case .transportFailure: self = .offline
        case .partialEffect: self = .partial
        case .unknownOutcome: self = .unknown
        default: self = .unavailable
        }
    }

    var message: String {
        switch self {
        case .unavailable: "The operation owner is unavailable."
        case .invalid: "The owner returned inconsistent information."
        case .stale: "The slot or operation changed. Read the current state again."
        case .expired: "The request expired."
        case .cancelled: "The request was cancelled."
        case .declined: "The request was declined."
        case .storage: "The owner could not read or save its records."
        case .offline: "The device or its service could not be reached."
        case .partial: "The owner reported a partial outcome."
        case .unknown: "The outcome still needs verification."
        }
    }
}

enum InstalledAction: String, CaseIterable, Identifiable, Hashable, Sendable {
    case update, profileRefresh, fullResign, reinstall, reinstallOriginal, remove
    var id: Self { self }

    var title: String {
        switch self {
        case .update: "Update"
        case .profileRefresh: "Renew Profiles Only"
        case .fullResign: "Full Resign"
        case .reinstall: "Reinstall from Retained App"
        case .reinstallOriginal: "Reinstall Original App"
        case .remove: "Remove from Device"
        }
    }
}

enum InstalledRestriction: String, Hashable, Sendable {
    case unavailable, inactive, missingPayload, changedSigner, incompatibleRelease, unresolvedEffect

    var message: String {
        switch self {
        case .unavailable: "The owner has no current eligibility information."
        case .inactive: "The app is inactive."
        case .missingPayload: "The required app payload is unavailable."
        case .changedSigner: "The installed signer requires owner review."
        case .incompatibleRelease: "The owner found no compatible release."
        case .unresolvedEffect: "An earlier operation needs review."
        }
    }
}

enum InstalledOffer: Hashable, Sendable {
    case available
    case blocked(InstalledRestriction)
}

struct InstalledPermissionChange: Hashable, Sendable {
    let bundle: EffectiveBundleID
    let added: [CatalogText]
    let removed: [CatalogText]
}

struct InstalledUpdateOffer: Hashable, Sendable {
    let release: ReleaseDescriptor
    let isSelfUpdate: Bool
    /// Missing detail and a confirmed empty delta have distinct presentation.
    let permissionChanges: [InstalledPermissionChange]?
}

struct InstalledTargetExpiry: Hashable, Sendable {
    let bundle: EffectiveBundleID
    let profile: ProfileID?
    let expiresAt: Date?
}

struct InstalledSlotIdentity: Hashable, Sendable, CustomStringConvertible {
    let key: InstalledApplicationKey
    let installedID: InstalledAppID

    var description: String { "InstalledSlotIdentity(<redacted>)" }
}

/// Read-only app projection. Eligibility and per-target metadata come from the composed owner.
struct InstalledSlot: Hashable, Sendable, Identifiable, CustomStringConvertible {
    let name: CatalogText
    let state: AppInstalledStateSnapshot
    let targets: [InstalledTargetExpiry]
    let offers: [InstalledAction: InstalledOffer]
    let update: InstalledUpdateOffer?
    let retainedArtifact: ArtifactRef?

    var id: InstalledApplicationKey { state.key }
    var record: InstalledApplicationRecord? { state.currentRecord ?? state.lastKnownGoodRecord }
    var identity: InstalledSlotIdentity? { record.map { InstalledSlotIdentity(key: id, installedID: $0.installedApplicationID) } }

    var hasCurrentRecord: Bool {
        state.presence == .present && state.currentRecord != nil && state.evidence.isInstalledReadback
    }

    func offersAction(_ action: InstalledAction) -> Bool {
        guard hasCurrentRecord, offers[action] == .available else { return false }
        switch action {
        case .update: return update != nil
        case .profileRefresh: return state.currentRecord?.activity == .active && state.currentRecord?.signer != nil
        case .reinstall, .fullResign: return retainedArtifact != nil
        default: return true
        }
    }

    func validate(request: InstalledInventoryRequest) throws {
        guard let record, state.operationID == request.operationID, request.context.contains(state.scope),
              request.context.contains(record.scope), state.scope == record.scope, state.generations == request.context.generations,
              name.value.utf8.count <= 256, record.key == id else { throw InstalledPresentationIssue.invalid }
        let targetIDs = Set(record.extensions.map(\.effectiveBundleID) + [id.effectiveBundleID])
        guard targetIDs.count == record.extensions.count + 1,
              targets.count <= targetIDs.count, Set(targets.map(\.bundle)).count == targets.count,
              targets.allSatisfy({ entry in
                  guard targetIDs.contains(entry.bundle), entry.expiresAt.map({ $0.timeIntervalSince1970.isFinite }) ?? true else { return false }
                  if let profile = entry.profile {
                      return record.profileBindings.contains { binding in
                          binding.target.effectiveBundleID == entry.bundle && binding.profileID == profile
                      } || record.extensions.contains { extensionRecord in
                          extensionRecord.effectiveBundleID == entry.bundle && extensionRecord.profileID == profile
                      }
                  }
                  return true
              }),
              retainedArtifact.map({ $0.id == record.artifactID && $0.manifestID == record.manifestID }) ?? true else {
            throw InstalledPresentationIssue.invalid
        }
        guard (update != nil) == (offers[.update] == .available) else { throw InstalledPresentationIssue.invalid }
        if let update {
            guard update.release.key.sourceApplication.sourceID == record.scope.sourceID,
                  update.release.key.sourceApplication.originalBundleID == record.originalMainBundleID,
                  update.release.id != record.releaseID else { throw InstalledPresentationIssue.stale }
            if let changes = update.permissionChanges {
                guard changes.count <= targetIDs.count, Set(changes.map(\.bundle)).count == changes.count,
                      changes.allSatisfy({ change in
                          targetIDs.contains(change.bundle)
                              && change.added.count <= SourceApplication.maximumPermissions
                              && change.removed.count <= SourceApplication.maximumPermissions
                              && Set(change.added).count == change.added.count
                              && Set(change.removed).count == change.removed.count
                              && Set(change.added).isDisjoint(with: change.removed)
                              && (change.added + change.removed).allSatisfy { $0.value.utf8.count <= 512 }
                      }) else { throw InstalledPresentationIssue.invalid }
            }
        }
        for action in InstalledAction.allCases where offers[action] == .available {
            guard offersAction(action) else { throw InstalledPresentationIssue.invalid }
        }
    }

    func validate(after previous: InstalledSlot, equalInventoryRevision: Bool) throws {
        guard state.observedAt >= previous.state.observedAt, let record, let old = previous.record else {
            throw InstalledPresentationIssue.stale
        }
        if old.installedApplicationID == record.installedApplicationID {
            guard record.revision >= old.revision, record.revision != old.revision || record == old else {
                throw InstalledPresentationIssue.stale
            }
        } else {
            guard !equalInventoryRevision, hasCurrentRecord, state.observedAt > previous.state.observedAt else {
                throw InstalledPresentationIssue.stale
            }
        }
        if equalInventoryRevision {
            guard state.currentRecord == previous.state.currentRecord, state.lastKnownGoodRecord == previous.state.lastKnownGoodRecord,
                  state.presence == previous.state.presence, state.evidence == previous.state.evidence,
                  name == previous.name, offers == previous.offers, targets == previous.targets,
                  update == previous.update, retainedArtifact == previous.retainedArtifact else {
                throw InstalledPresentationIssue.stale
            }
        }
    }

    var description: String { "InstalledSlot(<redacted>)" }
}

extension RedactedEvidence {
    var isInstalledReadback: Bool { level == .independentlyObserved || level == .cryptographicallyVerified }
}

struct InstalledInventoryRequest: Hashable, Sendable, CustomStringConvertible {
    let context: InstalledAppsContext
    let operationID: OperationID
    let deadline: MonotonicDeadline

    var description: String { "InstalledInventoryRequest(<redacted>)" }
}

struct InstalledOperationReference: Hashable, Sendable {
    let plan: AppPlan
    let handle: OperationHandle?
    var id: OperationID { plan.operationID }
}

struct InstalledInventory: Sendable {
    static let maximumVisibleSlots = 512
    static let maximumOperations = 128
    let request: InstalledInventoryRequest
    let revision: UInt64
    let slots: [InstalledSlot]
    let refreshOrder: [InstalledApplicationKey]
    let operations: [InstalledOperationReference]

    func validate(for request: InstalledInventoryRequest, after previous: Self?) throws {
        guard self.request == request, revision > 0 else { throw InstalledPresentationIssue.stale }
        guard slots.count <= Self.maximumVisibleSlots, Set(slots.map(\.id)).count == slots.count,
              Set(slots.compactMap { $0.record?.installedApplicationID }).count == slots.count,
              refreshOrder.count <= SelectionContext.maximumSelections, Set(refreshOrder).count == refreshOrder.count,
              operations.count <= Self.maximumOperations, Set(operations.map(\.id)).count == operations.count else {
            throw InstalledPresentationIssue.invalid
        }
        for slot in slots { try slot.validate(request: request) }
        let eligible = Set(slots.filter { $0.offersAction(.profileRefresh) }.map(\.id))
        guard Set(refreshOrder).isSubset(of: eligible),
              operations.allSatisfy({ reference in
                  request.context.contains(reference.plan.selection.scope)
                      && reference.plan.selection.generations == request.context.generations
                      && reference.plan.selection.configurationRevision == request.context.configurationRevision
                      && reference.handle.map { $0.operationID == reference.id } == true
              }) else { throw InstalledPresentationIssue.stale }

        if let previous {
            guard previous.revision <= revision else { throw InstalledPresentationIssue.stale }
            let equal = previous.revision == revision
            if equal {
                guard Set(previous.slots.map(\.id)) == Set(slots.map(\.id)),
                      previous.refreshOrder == refreshOrder else { throw InstalledPresentationIssue.stale }
            }
            let prior = Dictionary(uniqueKeysWithValues: previous.slots.map { ($0.id, $0) })
            for slot in slots {
                if let before = prior[slot.id] { try slot.validate(after: before, equalInventoryRevision: equal) }
            }
        }
    }
}

struct InstalledOperationDisclosure: Hashable, Sendable, CustomStringConvertible {
    enum Purpose: Hashable, Sendable {
        case submit(InstalledAction, count: Int)
        case recovery(RecoveryPlanAction)
    }

    let purpose: Purpose

    var title: String {
        switch purpose {
        case .submit(let action, _): action.title
        case .recovery(.reconcileEffects): "Verify Operation Outcome"
        case .recovery(.resumeLocalCheckpoint): "Resume Local Work"
        case .recovery(.startNewAttempt): "Start Authorized Attempt"
        case .recovery(.requireUserAction): "Review Owner Action"
        }
    }

    var details: [String] {
        switch purpose {
        case .submit(.remove, _): ["Remove this app from the selected device."]
        case .submit(.profileRefresh, let count): ["Renew profiles for \(count) selected app(s) without resigning them."]
        case .submit(_, let count): ["Send the reviewed operation for \(count) selected app(s) to the owner."]
        case .recovery(.reconcileEffects): ["Request device observations for the original operation. This does not repeat the device change."]
        case .recovery(.resumeLocalCheckpoint): ["Resume the exact local checkpoint the owner proposed."]
        case .recovery(.startNewAttempt): ["Authorize a fresh attempt after the owner has reconciled the previous effects."]
        case .recovery(.requireUserAction): ["The owner needs additional information."]
        }
    }

    var isDestructive: Bool {
        if case .submit(.remove, _) = purpose { return true }
        return false
    }

    var description: String { "InstalledOperationDisclosure(<redacted>)" }
}

typealias InstalledOperationDecision = @MainActor @Sendable (
    DecisionRequest, InstalledOperationDisclosure, IdentityDecisionScene, IdentityDecisionValidity
) async throws -> DecisionAnswer

/// Listing and readback supplement the existing M11 commands. Only the owner can issue recovery authority.
struct InstalledAppsAccess: Sendable {
    let owner: any AppManagementPort
    let clock: any MonotonicClock
    let deadline: @Sendable () throws -> MonotonicDeadline
    let read: @Sendable (InstalledInventoryRequest) async throws -> InstalledInventory
    let readResult: @Sendable (OperationSnapshot) async throws -> AppOperationResult
    let authorizeRecovery: (@Sendable (RecoveryPlan, DecisionRequest, DecisionAnswer) async throws -> RecoveryAuthorization)?
}
