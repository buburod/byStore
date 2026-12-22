import Combine
import Foundation
import ByStoreDomain

enum BundleEditorKind: String, CaseIterable, Identifiable, Hashable, Sendable {
    case propertyList, entitlements, identifier, profile, icon, extensions

    var id: Self { self }

    var title: String {
        switch self {
        case .propertyList: "Info.plist"
        case .entitlements: "Entitlements"
        case .identifier: "Custom Bundle Identifier"
        case .profile: "Provisioning Profile"
        case .icon: "App Icon"
        case .extensions: "Extension Policy"
        }
    }

    var isApplicationWide: Bool {
        self == .identifier || self == .icon || self == .extensions
    }

    var owner: ConfigurationModule {
        switch self {
        case .entitlements, .identifier, .profile: .provisioning
        case .propertyList, .icon, .extensions: .artifacts
        }
    }
}

/// A scene presents an owner-read manifest for one scoped app. The latest owner observation is
/// independent of the frozen editor request and must be checked again when the owner commits.
struct BundleEditorSubject: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let scope: SettingScope
    let configurationRevision: ConfigurationRevision
    let generations: ContextGenerations
    let installed: InstalledApplicationRecord?

    init(
        scope: SettingScope, configurationRevision: ConfigurationRevision,
        generations: ContextGenerations, installed: InstalledApplicationRecord? = nil
    ) throws {
        guard scope.kind == .application,
              (scope.identity.accountID != nil) == (generations.account != nil),
              (scope.identity.teamID != nil) == (generations.team != nil),
              (scope.identity.deviceID != nil) == (generations.device != nil),
              generations.session == nil || scope.identity.accountID != nil,
              generations.pairing == nil || scope.identity.deviceID != nil else {
            throw InstalledPresentationIssue.invalid
        }
        if case .installed(let key) = scope.identity.appID {
            guard let installed, installed.scope == scope.identity, installed.key == key else {
                throw InstalledPresentationIssue.stale
            }
        } else if installed != nil {
            throw InstalledPresentationIssue.invalid
        }
        self.scope = scope
        self.configurationRevision = configurationRevision
        self.generations = generations
        self.installed = installed
    }

    var description: String { "BundleEditorSubject(<redacted>)" }
    var debugDescription: String { description }
}

/// Metadata for the matching target, as listed by M07. An offered profile is still only a
/// candidate. M07 must validate it using the current device, team, certificate and plan.
struct BundleEditorProfile: Hashable, Identifiable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let id: ProfileID
    let uuid: UUID
    let name: CatalogText
    let expiresAt: Date
    var description: String { "BundleEditorProfile(<redacted>)" }
    var debugDescription: String { description }
}

struct BundleEditorSnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let subject: BundleEditorSubject
    let manifest: BundleManifest
    /// Retained executable targets, identified by path, kind, parent and both bundle IDs.
    let targets: [BundleTarget]
    let provisioning: M07ApplicationConfiguration
    let artifacts: M08ApplicationConfiguration
    let profiles: [BundleRelativePath: [BundleEditorProfile]]
    /// These preferences come from the validated M02 configuration at subject.configurationRevision.
    let prefersPropertyListSheet: Bool
    let prefersEntitlementsSheet: Bool
    /// An owner plan choice for this app. It is not a write of the global SET-048 preference.
    let extensionPolicy: M08AppExtensionCustomization

    func validate(for expected: BundleEditorSubject) throws {
        guard subject == expected, subject.scope == provisioning.scope, subject.scope == artifacts.scope else {
            throw InstalledPresentationIssue.stale
        }
        let editable = manifest.targets.filter { $0.kind != .nestedCode }
        guard !editable.isEmpty, targets.count == editable.count,
              targets.count <= ProvisionRequest.maximumTargets,
              Set(targets.map(\.path)).count == targets.count,
              Set(targets.map { $0.effectiveBundleID.rawValue.lowercased() }).count == targets.count,
              let main = targets.first(where: { $0.kind == .application }),
              targets.filter({ $0.kind == .application }).count == 1,
              main.originalBundleID == manifest.originalMainBundleID else {
            throw InstalledPresentationIssue.invalid
        }
        let paths = Dictionary(uniqueKeysWithValues: targets.map { ($0.path, $0) })
        guard editable.allSatisfy({ entry in
            guard let target = paths[entry.path] else { return false }
            return entry.originalBundleID == target.originalBundleID && entry.parentPath == target.parentPath
                && (entry.kind == .mainApplication) == (target.kind == .application)
        }), profiles.keys.allSatisfy({ paths[$0] != nil }),
            profiles.values.allSatisfy({ choices in
                choices.count <= ProvisionRequest.maximumOverrides
                    && Set(choices.map(\.id)).count == choices.count
                    && Set(choices.map(\.uuid)).count == choices.count
                    && choices.allSatisfy { $0.expiresAt.timeIntervalSince1970.isFinite }
            }) else { throw InstalledPresentationIssue.invalid }

        if case .catalog(let key) = expected.scope.identity.appID,
           manifest.originalMainBundleID != key.originalBundleID {
            throw InstalledPresentationIssue.stale
        }
        if let installed = expected.installed {
            guard installed.artifactID == manifest.artifactID, installed.manifestID == manifest.id,
                  installed.mainBundlePath == main.path, installed.originalMainBundleID == main.originalBundleID,
                  installed.key.effectiveBundleID == main.effectiveBundleID,
                  installed.extensions.count == targets.count - 1,
                  installed.extensions.allSatisfy({ entry in
                      guard let target = paths[entry.path], target.kind == .appExtension else { return false }
                      return target.effectiveBundleID == entry.effectiveBundleID
                          && target.originalBundleID == entry.originalBundleID && target.parentPath == entry.parentPath
                  }) else { throw InstalledPresentationIssue.stale }
        }
        for target in targets where target.kind == .appExtension {
            guard let parentPath = target.parentPath, let parent = paths[parentPath] else {
                throw InstalledPresentationIssue.invalid
            }
            try M07Settings.validateExtensionBundleIdentifier(target.effectiveBundleID, parent: parent.effectiveBundleID)
        }
    }

    func revision(for kind: BundleEditorKind) -> ConfigurationRevision {
        kind.owner == .provisioning ? provisioning.revision : artifacts.revision
    }

    func usesSheet(for kind: BundleEditorKind) -> Bool {
        switch kind {
        case .propertyList: prefersPropertyListSheet
        case .entitlements: prefersEntitlementsSheet
        default: true
        }
    }

    var description: String { "BundleEditorSnapshot(<redacted>)" }
    var debugDescription: String { description }
}

struct BundleEditAnchor: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let operation: OperationIdentity
    let scene: IdentityDecisionScene
    let subject: BundleEditorSubject
    let manifestID: ManifestID
    let manifestRevision: UInt64
    let target: BundleTarget
    let kind: BundleEditorKind
    let expectedRevision: ConfigurationRevision
    let deadline: MonotonicDeadline

    var description: String { "BundleEditAnchor(<redacted>)" }
    var debugDescription: String { description }
}

enum BundleProfileEdit: Hashable, Sendable {
    case remove
    case assign(BundleEditorProfile)
    case importProtected(ProfileCandidate, M07ProtectedProfileOverride)
}

enum BundleEditorChange: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case propertyList(M08PropertyListOverride?)
    case entitlements(M07EntitlementOverride?)
    case identifier(EffectiveBundleID?, appendTeamID: Bool)
    case profile(BundleProfileEdit)
    case icon(M08AlternateIconOverride?)
    case extensions(M08AppExtensionCustomization)

    var kind: BundleEditorKind {
        switch self {
        case .propertyList: .propertyList
        case .entitlements: .entitlements
        case .identifier: .identifier
        case .profile: .profile
        case .icon: .icon
        case .extensions: .extensions
        }
    }

    func validate(for anchor: BundleEditAnchor, snapshot: BundleEditorSnapshot) throws {
        guard kind == anchor.kind else { throw InstalledPresentationIssue.invalid }
        let target = anchor.target
        switch self {
        case .propertyList(let candidate):
            if let candidate {
                guard candidate.bundleIdentifier == target.originalBundleID,
                      candidate.values.keys.allSatisfy({ !["CFBundleIdentifier", "CFBundleExecutable", "CFBundlePackageType"].contains($0) })
                else { throw InstalledPresentationIssue.invalid }
            }
        case .entitlements(let candidate):
            guard candidate?.bundleIdentifier == target.effectiveBundleID || candidate == nil
            else { throw InstalledPresentationIssue.invalid }
        case .identifier(let candidate, _):
            // Reuse the canonical value validator, even for an uncommitted candidate.
            _ = try M07ApplicationConfiguration(scope: anchor.subject.scope, revision: anchor.expectedRevision,
                                                customBundleIdentifier: candidate)
        case .profile(.assign(let choice)):
            guard snapshot.profiles[target.path]?.contains(choice) == true else {
                throw InstalledPresentationIssue.declined
            }
        case .profile(.importProtected(let candidate, let reference)):
            guard candidate.operation == anchor.operation, candidate.target == target,
                  candidate.scope.scope == anchor.subject.scope.identity,
                  candidate.scope.generations == anchor.subject.generations,
                  candidate.hasTrustedSignature,
                  reference.bundleIdentifier == target.effectiveBundleID,
                  candidate.profileID.digest == reference.protectedProfile.id.digest.digest else {
                throw InstalledPresentationIssue.declined
            }
        case .icon(let candidate):
            guard candidate == nil || (
                candidate?.hasProtectedPNGReference == true
                    && candidate?.targetBundleIdentifier == target.effectiveBundleID
                    && candidate?.protectedPNG?.manifestID == anchor.manifestID
            ) else { throw InstalledPresentationIssue.invalid }
        case .profile(.remove), .extensions:
            break
        }
    }

    var description: String { "BundleEditorChange(\(kind.rawValue), <redacted>)" }
    var debugDescription: String { description }
}

enum BundleEditorEvidence: Hashable, Sendable {
    case artifact
    /// The plan and validation come from M07. A selection alone cannot certify a match.
    case provisioning(BundleAuthorizationPlan, ProfileValidation)
}

struct BundleEditorPreview: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let anchor: BundleEditAnchor
    let change: BundleEditorChange
    let evidence: BundleEditorEvidence

    func validate(for expected: BundleEditAnchor, snapshot: BundleEditorSnapshot, at now: Date) throws {
        guard anchor == expected else { throw InstalledPresentationIssue.stale }
        try change.validate(for: expected, snapshot: snapshot)
        switch evidence {
        case .artifact:
            guard change.kind.owner == .artifacts, change != .extensions(.useMainProfile) else {
                throw InstalledPresentationIssue.declined
            }
        case .provisioning(let plan, let validation):
            guard change.kind.owner == .provisioning || change == .extensions(.useMainProfile),
                  plan.operation == anchor.operation, plan.deadline == anchor.deadline,
                  plan.scope.scope == anchor.subject.scope.identity,
                  plan.scope.generations == anchor.subject.generations,
                  plan.planRevision == validation.planRevision,
                  validation.evaluatedAt <= now, now.timeIntervalSince1970.isFinite,
                  validation.isAuthorized else { throw InstalledPresentationIssue.declined }

            try validateGraph(plan.targets, original: snapshot.targets)
            let planned = plan.targets.first { $0.path == anchor.target.path }
            guard let planned,
                  let selected = validation.targets.first(where: { $0.targetPath == planned.path }),
                  Set(validation.targets.map(\.targetPath)) == Set(plan.targets.map(\.path)),
                  validation.targets.allSatisfy({ $0.profileID != nil }) else {
                throw InstalledPresentationIssue.declined
            }
            switch change {
            case .entitlements(.some(let overrides)):
                guard planned.entitlements == overrides.requestedEntitlements else {
                    throw InstalledPresentationIssue.declined
                }
            case .identifier(.some(let value), let appendTeamID):
                guard let teamID = anchor.subject.scope.identity.teamID else {
                    throw InstalledPresentationIssue.declined
                }
                let requested = appendTeamID ? value.rawValue + "." + teamID.rawValue : value.rawValue
                guard planned.effectiveBundleID.rawValue == requested else {
                    throw InstalledPresentationIssue.invalid
                }
            case .profile(.assign(let choice)):
                guard selected.profileID == choice.id, choice.expiresAt > now else {
                    throw InstalledPresentationIssue.declined
                }
            case .profile(.importProtected(let candidate, _)):
                try candidate.validateForAssignment(to: anchor.target, scope: plan.scope, at: now)
                guard candidate.profileID == selected.profileID,
                      candidate.profile.createdAt <= now,
                      candidate.profile.certificateIDs.contains(plan.identity.signingKey.certificateID),
                      candidate.profile.deviceIdentifiers.contains(plan.expectedDevice) else {
                    throw InstalledPresentationIssue.declined
                }
            case .extensions(.useMainProfile):
                _ = try M07MainProfileCompatibilityEvidence.evaluate(
                    expectedApplicationScope: anchor.subject.scope, expectedPlanRevision: plan.planRevision,
                    expectedTargets: plan.targets, validation: validation
                )
            default: break
            }
        }
    }

    private func validateGraph(_ proposed: [BundleTarget], original: [BundleTarget]) throws {
        guard proposed.count == original.count,
              Set(proposed.map(\.path)).count == proposed.count,
              Set(proposed.map { $0.effectiveBundleID.rawValue.lowercased() }).count == proposed.count else {
            throw InstalledPresentationIssue.invalid
        }
        let byPath = Dictionary(uniqueKeysWithValues: proposed.map { ($0.path, $0) })
        for old in original {
            guard let next = byPath[old.path], old.kind == next.kind,
                  old.originalBundleID == next.originalBundleID, old.parentPath == next.parentPath else {
                throw InstalledPresentationIssue.stale
            }
            if change.kind != .identifier, old.effectiveBundleID != next.effectiveBundleID {
                throw InstalledPresentationIssue.stale
            }
            if old.path != anchor.target.path {
                guard old.capabilities == next.capabilities, old.appGroups == next.appGroups,
                      old.entitlements == next.entitlements else { throw InstalledPresentationIssue.invalid }
            }
            if let parentPath = next.parentPath {
                guard let parent = byPath[parentPath] else { throw InstalledPresentationIssue.invalid }
                try M07Settings.validateExtensionBundleIdentifier(next.effectiveBundleID, parent: parent.effectiveBundleID)
            }
        }
    }

    var description: String { "BundleEditorPreview(\(anchor.kind.rawValue), <redacted>)" }
    var debugDescription: String { description }
}

struct BundleEditorLoad: Sendable {
    let snapshot: BundleEditorSnapshot
    /// Recovery is offered by the authoritative owner, with its last-good snapshot.
    var interrupted: BundleEditorPreview? = nil
}

enum BundleEditorOutcome: Sendable {
    case committed(BundleEditorSnapshot)
    /// Definitive owner settlement. Throwing after admission is treated as unknown instead.
    case rejected(InstalledPresentationIssue)
    case unresolved(InstalledPresentationIssue)
}

struct BundleEditorReadback: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let anchor: BundleEditAnchor
    let outcome: BundleEditorOutcome

    var description: String { "BundleEditorReadback(<redacted>)" }
    var debugDescription: String { description }
}

/// Constructor-injected M01 owner access. Prepare can stage a protected input; only the owner
/// may read a document, authorize a profile, handle a lease or CAS-write the accepted candidate.
/// An issued preview transfers its lease to that owner at save. After ambiguous handoff only
/// reconcile may settle it, including after scene loss or restart through the durable owner.
struct BundleCustomizationAccess {
    let clock: any MonotonicClock
    let wallTime: @MainActor () -> Date
    let deadline: @MainActor () throws -> MonotonicDeadline
    let read: @MainActor (BundleEditorSubject, MonotonicDeadline) async throws -> BundleEditorLoad
    let prepare: @MainActor (BundleEditAnchor, BundleEditorChange) async throws -> BundleEditorPreview
    let prepareFile: @MainActor (BundleEditAnchor, URL) async throws -> BundleEditorPreview
    let discard: @MainActor (BundleEditAnchor) async throws -> Void
    let save: @MainActor (BundleEditorPreview) async throws -> BundleEditorReadback
    let reconcile: @MainActor (BundleEditAnchor, MonotonicDeadline) async throws -> BundleEditorReadback
}

@MainActor
final class BundleCustomizationModel: ObservableObject {
    @Published private(set) var snapshot: BundleEditorSnapshot?
    @Published private(set) var selection: BundleRelativePath?
    @Published private(set) var anchor: BundleEditAnchor?
    @Published private(set) var preview: BundleEditorPreview?
    @Published private(set) var issue: InstalledPresentationIssue?
    @Published private(set) var isBusy = false
    @Published private(set) var unresolved: BundleEditAnchor?
    @Published private(set) var didSave = false
    private var pending: (BundleEditorPreview, BundleEditorSnapshot)?
    private var readTask: Task<Void, Never>?
    private var prepareTask: Task<Void, Never>?
    private var lifecycle = UUID()
    private var snapshotIsCurrent = false
    private var latestEdit: OperationIdentity?

    let subject: BundleEditorSubject
    private let access: BundleCustomizationAccess
    private let scene: @MainActor () -> IdentityDecisionScene?

    init(subject: BundleEditorSubject, access: BundleCustomizationAccess,
         scene: @escaping @MainActor () -> IdentityDecisionScene?) {
        self.subject = subject
        self.access = access
        self.scene = scene
    }

    @discardableResult
    func reload() -> Task<Void, Never>? {
        guard pending == nil, !isBusy, let origin = scene() else { return nil }
        endEdit()
        let current = lifecycle
        issue = nil
        didSave = false
        snapshotIsCurrent = false
        isBusy = true
        let task = Task {
            defer { if current == lifecycle { isBusy = false } }
            do {
                let deadline = try access.deadline()
                try check(origin, deadline)
                let load = try await access.read(subject, deadline)
                guard current == lifecycle else { return }
                try check(origin, deadline)
                let result = load.snapshot
                try result.validate(for: subject)
                if let previous = snapshot {
                    guard result.manifest.id == previous.manifest.id,
                          result.manifest.revision >= previous.manifest.revision,
                          result.manifest.revision != previous.manifest.revision || result.manifest == previous.manifest,
                          result.provisioning == previous.provisioning
                            || result.provisioning.revision.rawValue > previous.provisioning.revision.rawValue,
                          result.artifacts.revision.rawValue > previous.artifacts.revision.rawValue
                            || (result.artifacts == previous.artifacts && result.extensionPolicy == previous.extensionPolicy)
                    else { throw InstalledPresentationIssue.stale }
                }
                if let interrupted = load.interrupted {
                    let frozen = interrupted.anchor
                    guard frozen.subject == subject, frozen.manifestID == result.manifest.id,
                          frozen.manifestRevision == result.manifest.revision,
                          frozen.expectedRevision == result.revision(for: frozen.kind),
                          result.targets.contains(frozen.target),
                          offers(frozen.kind, for: frozen.target) else {
                        throw InstalledPresentationIssue.stale
                    }
                    try interrupted.change.validate(for: frozen, snapshot: result)
                    pending = (interrupted, result)
                    unresolved = frozen
                    issue = .unknown
                }
                snapshot = result
                snapshotIsCurrent = true
                if !result.targets.contains(where: { $0.path == selection }) {
                    selection = result.targets.first { $0.kind == .application }?.path
                }
            } catch {
                if current == lifecycle { issue = InstalledPresentationIssue(error) }
            }
        }
        readTask = task
        return task
    }

    func select(_ path: BundleRelativePath) {
        guard pending == nil, (!isBusy || anchor != nil), snapshot?.targets.contains(where: { $0.path == path }) == true,
              selection != path else { return }
        endEdit()
        selection = path
        issue = nil
        didSave = false
    }

    func offers(_ kind: BundleEditorKind, for target: BundleTarget) -> Bool {
        (!kind.isApplicationWide || target.kind == .application) && (kind != .icon || subject.installed != nil)
    }

    func canEdit(_ kind: BundleEditorKind, target: BundleTarget) -> Bool {
        snapshotIsCurrent && pending == nil && !isBusy && issue != .stale && offers(kind, for: target)
    }

    func begin(_ kind: BundleEditorKind) {
        guard let snapshot, let selected = snapshot.targets.first(where: { $0.path == selection }),
              canEdit(kind, target: selected), let origin = scene() else { return }
        endEdit()
        issue = nil
        didSave = false
        do {
            let deadline = try access.deadline()
            try check(origin, deadline)
            anchor = BundleEditAnchor(
                operation: OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID())),
                scene: origin, subject: subject, manifestID: snapshot.manifest.id, manifestRevision: snapshot.manifest.revision,
                target: selected, kind: kind, expectedRevision: snapshot.revision(for: kind), deadline: deadline
            )
            latestEdit = anchor?.operation
        } catch { issue = InstalledPresentationIssue(error) }
    }

    @discardableResult
    func prepare(_ change: BundleEditorChange, for expected: BundleEditAnchor) -> Task<Void, Never>? {
        requestPreview(for: expected, matching: change) { try await self.access.prepare(expected, change) }
    }

    @discardableResult
    func prepareFile(_ url: URL, for expected: BundleEditAnchor) -> Task<Void, Never>? {
        guard expected.kind == .icon || expected.kind == .profile else { return nil }
        return requestPreview(for: expected, matching: nil) { try await self.access.prepareFile(expected, url) }
    }

    func report(_ error: any Error, for expected: BundleEditAnchor) {
        guard anchor == expected, scene() == expected.scene else { return }
        issue = InstalledPresentationIssue(error)
    }

    private func requestPreview(
        for expected: BundleEditAnchor, matching change: BundleEditorChange?,
        invoke: @escaping @MainActor () async throws -> BundleEditorPreview
    ) -> Task<Void, Never>? {
        guard anchor == expected, let snapshot, !isBusy, preview == nil, pending == nil else { return nil }
        issue = nil
        isBusy = true
        let task = Task {
            var invoked = false
            do {
                try check(expected.scene, expected.deadline)
                if let change {
                    try change.validate(for: expected, snapshot: snapshot)
                    _ = try expectedOwnerValues(after: change, anchor: expected, original: snapshot)
                }
                invoked = true
                let candidate = try await invoke()
                try check(expected.scene, expected.deadline)
                guard anchor == expected else { throw InstalledPresentationIssue.stale }
                if let change {
                    guard candidate.change == change else { throw InstalledPresentationIssue.invalid }
                } else {
                    switch candidate.change {
                    case .profile(.importProtected), .icon(.some): break
                    default: throw InstalledPresentationIssue.invalid
                    }
                }
                try candidate.validate(for: expected, snapshot: snapshot, at: access.wallTime())
                if change == nil {
                    _ = try expectedOwnerValues(after: candidate.change, anchor: expected, original: snapshot)
                }
                preview = candidate
                isBusy = false
            } catch {
                if anchor == expected {
                    issue = InstalledPresentationIssue(error)
                    if issue == .stale { snapshotIsCurrent = false }
                    // Retire the operation ID once it may have allocated an owner lease.
                    if invoked { anchor = nil }
                    isBusy = false
                }
                if invoked {
                    // Cleanup has an owner lifetime independent of a cancelled read/picker task.
                    await Task { await self.discard(expected) }.value
                }
            }
        }
        prepareTask = task
        return task
    }

    @discardableResult
    func save(_ proposed: BundleEditorPreview) -> Task<Void, Never>? {
        guard preview == proposed, anchor == proposed.anchor, let snapshot,
              snapshotIsCurrent, !isBusy, pending == nil else { return nil }
        let expected = proposed.anchor
        do { try check(expected.scene, expected.deadline) }
        catch {
            endEdit()
            issue = InstalledPresentationIssue(error)
            return nil
        }
        let current = lifecycle
        pending = (proposed, snapshot)
        anchor = nil
        preview = nil
        isBusy = true
        issue = nil
        // This task belongs to the owner once admitted. Scene loss only detaches presentation.
        return Task {
            do {
                guard current == lifecycle else { throw InstalledPresentationIssue.cancelled }
                try check(expected.scene, expected.deadline)
            } catch {
                pending = nil
                isBusy = false
                if current == lifecycle { issue = InstalledPresentationIssue(error) }
                await Task { await self.discard(expected) }.value
                return
            }
            do {
                let receipt = try await access.save(proposed)
                guard current == lifecycle, !expected.deadline.isExpired(at: access.clock.now()) else {
                    throw InstalledPresentationIssue.unknown
                }
                try settle(receipt, proposed: proposed, original: snapshot)
            } catch {
                markUnresolved(expected, issue: InstalledPresentationIssue(error))
            }
        }
    }

    @discardableResult
    func reconcile() -> Task<Void, Never>? {
        guard let (proposed, original) = pending, unresolved == proposed.anchor,
              !isBusy, let origin = scene() else { return nil }
        isBusy = true
        let task = Task {
            defer { isBusy = false }
            do {
                let deadline = try access.deadline()
                try check(origin, deadline)
                let receipt = try await access.reconcile(proposed.anchor, deadline)
                try check(origin, deadline)
                try settle(receipt, proposed: proposed, original: original, observedIn: origin)
            } catch {
                markUnresolved(proposed.anchor, issue: InstalledPresentationIssue(error))
            }
        }
        readTask = task
        return task
    }

    func endEdit() {
        let issued = preview
        let wasEditing = anchor != nil
        anchor = nil
        preview = nil
        prepareTask?.cancel()
        prepareTask = nil
        if let issued { Task { await discard(issued.anchor) } }
        if pending == nil, wasEditing { isBusy = false }
    }

    func disappear() {
        lifecycle = UUID()
        snapshotIsCurrent = false
        readTask?.cancel()
        readTask = nil
        endEdit()
        if pending == nil { isBusy = false }
    }

    private func settle(
        _ receipt: BundleEditorReadback, proposed: BundleEditorPreview, original: BundleEditorSnapshot,
        observedIn observer: IdentityDecisionScene? = nil
    ) throws {
        guard receipt.anchor == proposed.anchor, pending?.0 == proposed else {
            throw InstalledPresentationIssue.stale
        }
        let isVisible = scene() == (observer ?? proposed.anchor.scene)
        switch receipt.outcome {
        case .committed(let current):
            try current.validate(for: subject)
            try validateCommitted(current, original: original, preview: proposed)
            guard isVisible else {
                // A fresh observer can independently read back the owner receipt.
                markUnresolved(proposed.anchor, issue: .unknown)
                return
            }
            snapshot = current
            snapshotIsCurrent = true
            didSave = true
            issue = nil
        case .rejected(let failure):
            if failure == .partial || failure == .unknown {
                markUnresolved(proposed.anchor, issue: failure)
                return
            }
            if failure == .stale { snapshotIsCurrent = false }
            if isVisible { issue = failure }
        case .unresolved(let reason):
            markUnresolved(proposed.anchor, issue: reason)
            return
        }
        isBusy = false
        unresolved = nil
        pending = nil
    }

    private func markUnresolved(_ expected: BundleEditAnchor, issue cause: InstalledPresentationIssue) {
        guard pending?.0.anchor == expected else { return }
        isBusy = false
        unresolved = expected
        issue = cause == .partial ? .partial : .unknown
    }

    private func discard(_ abandoned: BundleEditAnchor) async {
        do { try await access.discard(abandoned) }
        catch {
            // The owner retains failed cleanup for recovery. A secondary failure cannot replace
            // the already reported reason or publish another editor's state.
            if latestEdit == abandoned.operation, anchor == nil, scene() == abandoned.scene,
               issue == nil, pending == nil, snapshotIsCurrent { issue = .storage }
        }
    }

    private func check(_ origin: IdentityDecisionScene, _ deadline: MonotonicDeadline) throws {
        try Task.checkCancellation()
        guard scene() == origin else { throw InstalledPresentationIssue.stale }
        guard !deadline.isExpired(at: access.clock.now()) else { throw InstalledPresentationIssue.expired }
    }
}

/// Check an owner's authoritative readback against the frozen edit. This does not bypass CAS,
/// create records, or publish a proposed signing plan as installed state.
private func validateCommitted(
    _ committed: BundleEditorSnapshot, original: BundleEditorSnapshot, preview: BundleEditorPreview
) throws {
    let expected = preview.anchor
    let next = try expected.expectedRevision.successor()
    guard committed.revision(for: expected.kind) == next,
          committed.manifest == original.manifest, committed.targets == original.targets,
          committed.prefersPropertyListSheet == original.prefersPropertyListSheet,
          committed.prefersEntitlementsSheet == original.prefersEntitlementsSheet else {
        throw InstalledPresentationIssue.stale
    }
    let (provisioning, artifacts, extensionPolicy) = try expectedOwnerValues(
        after: preview.change, anchor: expected, original: original
    )
    guard committed.provisioning == provisioning, committed.artifacts == artifacts,
          committed.extensionPolicy == extensionPolicy else { throw InstalledPresentationIssue.invalid }
}

private func expectedOwnerValues(
    after change: BundleEditorChange, anchor: BundleEditAnchor, original: BundleEditorSnapshot
) throws -> (M07ApplicationConfiguration, M08ApplicationConfiguration, M08AppExtensionCustomization) {
    let next = try anchor.expectedRevision.successor()
    let previousM07 = original.provisioning
    let previousM08 = original.artifacts
    var assignments = previousM07.assignedProfileHints
    var identifier = previousM07.customBundleIdentifier
    var entitlements = previousM07.entitlementOverrides
    var protectedOverrides = previousM07.protectedProfileOverrides
    var propertyLists = previousM08.propertyListOverrides
    var icon = previousM08.alternateIcon
    var policy = original.extensionPolicy

    switch change {
    case .propertyList(let value):
        propertyLists = replacing(propertyLists, matching: { $0.bundleIdentifier == anchor.target.originalBundleID }, with: value)
    case .entitlements(let value):
        entitlements = replacing(entitlements, matching: { $0.bundleIdentifier == anchor.target.effectiveBundleID }, with: value)
    case .identifier(let value, _): identifier = value
    case .icon(let value): icon = try value ?? M08AlternateIconOverride()
    case .extensions(let value): policy = value
    case .profile(let change):
        let bundleID = anchor.target.effectiveBundleID
        let profileUUID: UUID?
        let reference: M07ProtectedProfileOverride?
        switch change {
        case .remove: (profileUUID, reference) = (nil, nil)
        case .assign(let choice): (profileUUID, reference) = (choice.uuid, nil)
        case .importProtected(let candidate, let protectedProfile):
            (profileUUID, reference) = (candidate.profile.profileUUID, protectedProfile)
        }
        let assignment = try profileUUID.map { try M07ProfileAssignment(bundleIdentifier: bundleID, profileUUID: $0) }
        assignments = replacing(assignments, matching: { $0.bundleIdentifier == bundleID }, with: assignment) ?? []
        protectedOverrides = replacing(protectedOverrides, matching: { $0.bundleIdentifier == bundleID }, with: reference)
    }
    let m07 = try M07ApplicationConfiguration(
        scope: previousM07.scope, revision: anchor.kind.owner == .provisioning ? next : previousM07.revision,
        assignedProfileHints: assignments, customBundleIdentifier: identifier, requestsMainProfileReuse: previousM07.requestsMainProfileReuse,
        entitlementOverrides: entitlements, protectedProfileOverrides: protectedOverrides
    )
    let m08 = try M08ApplicationConfiguration(
        scope: previousM08.scope, revision: anchor.kind.owner == .artifacts ? next : previousM08.revision,
        propertyListOverrides: propertyLists, alternateIcon: icon
    )
    return (m07, m08, policy)
}

private func replacing<Value>(_ values: [Value]?, matching: (Value) -> Bool, with value: Value?) -> [Value]? {
    if values == nil, value == nil { return nil }
    var result = values?.filter { !matching($0) } ?? []
    if let value { result.append(value) }
    return result
}
