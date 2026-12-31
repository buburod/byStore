import Combine
import Foundation
import ByStoreDomain

/// The selected team comes from M03. This value does not select a team or issue a session.
struct PortalResourcesContext: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let owner: AccountTeamScope
    let configuration: ConfigSnapshotID
    let accountName: String?
    let membership: TeamMembershipSnapshot

    init(account: AccountSnapshot, owner: AccountTeamScope, configuration: ConfigSnapshotID) throws {
        let configurationScope = try SettingScope(identity: configuration.scope)
        let accountScope = try Scope(installationID: owner.installationID, accountID: owner.accountID)
        guard account.status == .verified, account.reference.accountID == owner.accountID,
              account.reference.generation == owner.generations.account,
              let selected = account.selectedMembership,
              selected.accountTeam.appleTeamID == owner.teamID,
              let membership = account.memberships.first(where: { $0.reference == selected }),
              configuration.schemaVersion == SettingSchema.v1Version,
              configuration.scope.installationID == owner.installationID,
              configurationScope.kind == .global || configuration.scope == owner.scope
                  || configuration.scope == accountScope else {
            throw PortalScreenIssue.stale
        }
        self.owner = owner
        self.configuration = configuration
        self.accountName = account.displayName
        self.membership = membership
    }

    var description: String { "PortalResourcesContext(<redacted>)" }
    var debugDescription: String { description }
}

/// This M01 composition adapter exposes only the existing M03/M05 read path to the screen.
struct PortalResourcesAccess: Sendable {
    private let session: @Sendable (AccountTeamScope) async throws -> SessionLease
    let showsCertificateMetadata: Bool
    private let portal: any PortalPort
    private let clock: any MonotonicClock
    private let deadline: @Sendable () throws -> MonotonicDeadline

    init(accounts: any AccountsPort, portal: any PortalPort, clock: any MonotonicClock,
         deadline: @escaping @Sendable () throws -> MonotonicDeadline) {
        self.session = { scope in try await accounts.lease(scope, purpose: .portalRead) }
        showsCertificateMetadata = false
        self.portal = portal
        self.clock = clock
        self.deadline = deadline
    }

    init(lease: SessionLease, portal: any PortalPort, clock: any MonotonicClock,
         deadline: @escaping @Sendable () throws -> MonotonicDeadline) {
        showsCertificateMetadata = true
        self.session = { scope in
            try lease.validate(scope: scope, purpose: .portalRead, at: clock.now())
            return lease
        }
        self.portal = portal
        self.clock = clock
        self.deadline = deadline
    }

    fileprivate func open(_ context: PortalResourcesContext) async throws -> PortalResourceRead {
        try Task.checkCancellation()
        let deadline = try deadline()
        guard !deadline.isExpired(at: clock.now()) else { throw PortalScreenIssue.expired }
        let lease = try await session(context.owner)
        try Task.checkCancellation()
        try lease.validate(scope: context.owner, purpose: .portalRead, at: clock.now())
        let bounded = MonotonicDeadline(instant: min(deadline.instant, lease.deadline.instant))
        guard !bounded.isExpired(at: clock.now()) else { throw PortalScreenIssue.expired }
        return PortalResourceRead(owner: context.owner, portal: portal, clock: clock, lease: lease, deadline: bounded)
    }
}

/// A pagination series retains the exact lease inside the read adapter. Published state contains
/// only the validated resource metadata.
private struct PortalResourceRead: Sendable {
    let owner: AccountTeamScope
    let portal: any PortalPort
    let clock: any MonotonicClock
    let lease: SessionLease
    let deadline: MonotonicDeadline

    func page(_ kind: PortalResourceKind, _ page: PortalPageRequest) async throws -> PortalSnapshot {
        try Task.checkCancellation()
        let query = try PortalQuery(scope: owner, kind: kind, page: page, deadline: deadline)
        try query.validate(session: lease, at: clock.now())
        let snapshot = try await portal.resources(query, session: lease)
        try Task.checkCancellation()
        try snapshot.validate(query: query, session: lease, at: clock.now())
        guard snapshot.fetchedAt.timeIntervalSince1970.isFinite else { throw PortalScreenIssue.invalid }
        return snapshot
    }
}

enum PortalScreenIssue: Error, Equatable, Sendable {
    case cancelled, stale, expired, reauthenticate, unavailable, invalid, connection, storage, incomplete, unverified, failed

    init(_ error: any Error) {
        if let issue = error as? Self { self = issue; return }
        if error is CancellationError { self = .cancelled; return }
        guard let failure = error as? Failure else { self = .failed; return }
        if failure.recoveryAction == .reauthenticate { self = .reauthenticate; return }
        switch failure.code {
        case .cancelled: self = .cancelled
        case .staleGeneration: self = .stale
        case .deadlineExceeded: self = .expired
        case .unavailable: self = .unavailable
        case .invalidInput, .integrityFailure: self = .invalid
        case .transportFailure: self = .connection
        case .persistenceFailure: self = .storage
        case .partialEffect: self = .incomplete
        case .unknownOutcome: self = .unverified
        default: self = .failed
        }
    }

    var message: String {
        switch self {
        case .cancelled: "The read was cancelled."
        case .stale: "The team, resource revision or page changed. Refresh the inventory."
        case .expired: "The read expired. Refresh with a current account session."
        case .reauthenticate: "Reconnect the selected account in Accounts."
        case .unavailable: "The Portal owner could not provide this resource list for the current account."
        case .invalid: "The Portal returned invalid or contradictory resource data."
        case .connection: "The Portal could not be reached. Check the connection and refresh."
        case .storage: "The Portal owner could not read the required resource records."
        case .incomplete: "The Portal returned an incomplete inventory."
        case .unverified: "The Portal could not verify this observation."
        case .failed: "The Portal could not complete this read."
        }
    }
}

enum PortalInventoryPhase: Equatable {
    case inactive, unavailable, loading, more, current, failed(PortalScreenIssue)
}

/// The scope and revisions remain bound to the exact complete inventory accepted from M05.
struct PortalInventory: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    let revision: PortalSnapshotRevision
    let fetchedAt: Date
    let resources: [PortalResource]

    var description: String { "PortalInventory(<redacted>)" }
    var debugDescription: String { description }
}

private struct PortalInventoryScan {
    let reader: PortalResourceRead
    let revision: PortalSnapshotRevision
    let fetchedAt: Date
    var next: PortalPageRequest?
    var pageCount = 0
    var resources: [PortalResource] = []
    private var keys: Set<PortalResourceKey> = []

    init(reader: PortalResourceRead, first: PortalSnapshot) {
        self.reader = reader
        revision = first.revision
        fetchedAt = first.fetchedAt
        next = first.page
    }

    mutating func append(_ page: PortalSnapshot) throws {
        // Use the existing M05 discovery ceiling for one collection.
        guard pageCount < 1_024, resources.count + page.resources.count <= 1_024 * PortalPageRequest.maximumPageSize else {
            throw PortalScreenIssue.incomplete
        }
        guard page.page == next, page.revision == revision, page.fetchedAt == fetchedAt else {
            throw PortalScreenIssue.stale
        }
        let newKeys = Set(page.resources.map(\.key))
        guard keys.isDisjoint(with: newKeys) else { throw PortalScreenIssue.invalid }
        pageCount += 1
        keys.formUnion(newKeys)
        resources.append(contentsOf: page.resources)
        next = page.nextPage
    }
}

/// Presentation previews have no command, consent or dispatch capability. The exact M05
/// command and admission contract remain required for any future executable operation.
enum PortalPreviewAction: Hashable, Sendable {
    case create, edit, disableDevice, remove, associate, associateGroup(PortalResourceKey), dissociate(PortalResourceKey)
    case removeAllProfiles, downloadProfile

    var title: String {
        switch self {
        case .create: "Preview creation"
        case .edit: "Preview changes"
        case .disableDevice: "Preview disabling device"
        case .remove: "Preview removal"
        case .associate, .associateGroup: "Preview adding a group association"
        case .dissociate: "Preview removing association"
        case .removeAllProfiles: "Preview deleting all profiles"
        case .downloadProfile: "Preview profile download"
        }
    }

    var explanation: String {
        switch self {
        case .create: "Creation requires the exact new resource and owner-confirmed availability."
        case .edit: "Changes would update the selected Portal resource."
        case .disableDevice: "Disabling affects the device’s registration on this team. The local paired device stays selected."
        case .remove: "Removal permanently deletes the selected resource from the team. Apps or profiles that depend on it may be affected."
        case .associate:
            "Load App groups to preview a link between this App ID and a specific observed group."
        case .associateGroup:
            "A change would link this App ID to the displayed group on the same team."
        case .dissociate: "A change would unlink the displayed group from the selected App ID without deleting either resource."
        case .removeAllProfiles: "Deleting these profiles would permanently remove them from this team. Apps using the profiles may be affected."
        case .downloadProfile: "The owning profile workflow must authorize protected profile delivery."
        }
    }
}

struct PortalResourcePreview: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    let id = UUID()
    let action: PortalPreviewAction
    let kind: PortalResourceKind
    let resource: PortalResource?
    let revision: PortalSnapshotRevision
    let groupRevision: PortalSnapshotRevision?
    let affectedCount: Int?
    let warnsAboutLastObservedGroup: Bool

    var availability: String {
        switch action {
        case .disableDevice:
            "Device disable is unavailable. The Portal owner provides no admitted disable operation."
        case .removeAllProfiles:
            "Bulk deletion is unavailable. The Portal owner has no admitted bulk operation."
        case .downloadProfile:
            "Protected profile delivery is unavailable in this screen."
        default:
            "Execution is unavailable pending operation-specific Portal protocol verification."
        }
    }

    var description: String { "PortalResourcePreview(<redacted>)" }
    var debugDescription: String { description }
}

/// Optional presentation of an existing M05 receipt supplied by the owning composition.
/// List observations never create, replace or promote this operation evidence.
struct PortalResourceHistory: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let configuration: ConfigSnapshotID
    let receipt: PortalReceipt

    var message: String {
        switch receipt.certainty {
        case .confirmed: "The Portal owner confirmed the operation."
        case .partial: "The Portal owner reported a partial outcome. Review the original operation before attempting it again."
        case .unknown: "The operation outcome is unknown. Use the owning recovery flow."
        default: "The Portal owner has not confirmed the operation."
        }
    }

    var itemStates: [PortalResourceKey: PortalResourceState] {
        let keys = receipt.effectReceipt.subjectIDs.compactMap { subject -> PortalResourceKey? in
            guard case .accountTeamResource(let resource) = subject else { return nil }
            return try? PortalResourceKey(identity: resource)
        }
        var result: [PortalResourceKey: PortalResourceState] = [:]
        for key in keys { result[key] = .unknown }
        for item in receipt.resourceResults { result[item.key] = item.state }
        return result
    }

    var description: String { "PortalResourceHistory(<redacted>)" }
    var debugDescription: String { description }
}

@MainActor
final class PortalResourcesPresentationModel: ObservableObject {
    static let kinds: [PortalResourceKind] = [.device, .appID, .appGroup, .profile]

    @Published private(set) var context: PortalResourcesContext?
    @Published private(set) var kind: PortalResourceKind = .device
    @Published private(set) var phase: PortalInventoryPhase = .inactive
    @Published private(set) var inventory: PortalInventory?
    @Published private(set) var stagedResources: [PortalResource] = []
    @Published private(set) var selected: PortalResource?
    @Published private(set) var preview: PortalResourcePreview?
    @Published private(set) var history: PortalResourceHistory?

    private let access: PortalResourcesAccess?
    private let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    private var visible = false
    private var presentation = UUID()
    private var panel = UUID()
    private var selection = UUID()
    private var read: Task<Void, Never>?
    private var scan: PortalInventoryScan?
    private var accepted: [PortalResourceKind: PortalInventory] = [:]
    private var acceptedScene: IdentityDecisionScene?

    init(access: PortalResourcesAccess?, scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?) {
        self.access = access
        self.scene = scene
    }

    func appear(_ context: PortalResourcesContext?) -> Task<Void, Never>? {
        let changed = self.context != context
        if changed {
            disappear()
            self.context = context
            accepted.removeAll()
            inventory = nil
            selected = nil
            history = nil
        }
        guard changed || !visible || scene() != acceptedScene else { return nil }
        visible = true
        return refresh()
    }

    func disappear() {
        visible = false
        presentation = UUID()
        acceptedScene = nil
        invalidatePanel()
        phase = .inactive
    }

    var resourceKinds: [PortalResourceKind] {
        access?.showsCertificateMetadata == true ? Self.kinds + [.certificate] : Self.kinds
    }

    func show(_ kind: PortalResourceKind) -> Task<Void, Never>? {
        guard visible, resourceKinds.contains(kind), self.kind != kind else { return nil }
        self.kind = kind
        inventory = accepted[kind]
        selected = nil
        return refresh()
    }

    func collectionAction() -> @MainActor (PortalResourceKind) -> Task<Void, Never>? {
        let lifetime = presentation
        let expected = panel
        return { [weak self] kind in
            guard let self, self.presentation == lifetime, self.panel == expected,
                  let scene = self.acceptedScene, self.isCurrent(expected, scene: scene, checkCancellation: false) else { return nil }
            return self.show(kind)
        }
    }

    func refreshAction() -> @MainActor () -> Task<Void, Never>? {
        let lifetime = presentation
        let expected = panel
        let currentScene = scene()
        return { [weak self] in
            guard let self, self.presentation == lifetime, self.panel == expected,
                  self.scene() == currentScene else { return nil }
            return self.refresh()
        }
    }

    @discardableResult
    func refresh() -> Task<Void, Never>? {
        guard visible else { return nil }
        invalidatePanel()
        acceptedScene = scene()
        guard let access, let current = acceptedScene, let context else {
            phase = .unavailable
            return nil
        }
        phase = .loading
        let expected = panel
        let kind = kind
        let task = Task { @MainActor [weak self] in
            guard let self, self.isCurrent(expected, scene: current) else { return }
            do {
                let reader = try await access.open(context)
                guard self.isCurrent(expected, scene: current) else { return }
                let first = try await reader.page(kind, PortalPageRequest())
                guard self.isCurrent(expected, scene: current) else { return }
                self.scan = PortalInventoryScan(reader: reader, first: first)
                try self.accept(first)
            } catch {
                self.fail(error, expected: expected, scene: current)
            }
        }
        read = task
        return task
    }

    func paginationAction() -> @MainActor () -> Task<Void, Never>? {
        let expected = panel
        let next = scan?.next
        return { [weak self] in
            guard let self, let next, self.panel == expected, self.scan?.next == next, self.phase == .more,
                  let reader = self.scan?.reader, let current = self.acceptedScene, self.isCurrent(expected, scene: current) else {
                return nil
            }
            self.phase = .loading
            let kind = self.kind
            let task = Task { @MainActor [weak self] in
                guard let self, self.isCurrent(expected, scene: current) else { return }
                do {
                    let page = try await reader.page(kind, next)
                    guard self.isCurrent(expected, scene: current) else { return }
                    try self.accept(page)
                } catch {
                    self.fail(error, expected: expected, scene: current)
                }
            }
            self.read = task
            return task
        }
    }

    func selectionAction(_ resource: PortalResource) -> @MainActor () -> Void {
        let expected = panel
        return { [weak self] in
            guard let self, self.isCurrentInventory(expected), self.inventory?.resources.contains(resource) == true else { return }
            self.selection = UUID()
            self.preview = nil
            self.selected = resource
        }
    }

    func previewAction(_ action: PortalPreviewAction) -> @MainActor () -> Void {
        let expected = panel
        let selected = selection
        return { [weak self] in
            guard let self, self.kind != .certificate, self.isCurrentInventory(expected),
                  self.selection == selected, let inventory = self.inventory else { return }
            let resource: PortalResource?
            var count: Int?
            var groupRevision: PortalSnapshotRevision?
            var lastGroup = false
            switch action {
            case .create:
                resource = nil
            case .removeAllProfiles:
                guard self.kind == .profile, !inventory.resources.isEmpty else { return }
                resource = nil
                count = inventory.resources.count
            default:
                guard let target = self.selected else { return }
                resource = target
                switch action {
                case .disableDevice: guard target.kind == .device else { return }
                case .associate: guard target.kind == .appID else { return }
                case .associateGroup(let key):
                    guard self.observedAssociationGroups.contains(where: { $0.key == key }),
                          let groups = self.accepted[.appGroup] else { return }
                    groupRevision = groups.revision
                case .dissociate(let key):
                    guard case .appID(let appID) = target, appID.appGroupKeys.contains(key) else { return }
                    lastGroup = appID.appGroupKeys.count == 1
                case .downloadProfile: guard target.kind == .profile else { return }
                default: break
                }
            }
            self.preview = PortalResourcePreview(action: action, kind: self.kind, resource: resource,
                revision: inventory.revision, groupRevision: groupRevision, affectedCount: count,
                warnsAboutLastObservedGroup: lastGroup)
        }
    }

    func dismissPreview(_ expected: PortalResourcePreview) {
        if preview == expected { preview = nil }
    }

    func applyHistory(_ history: PortalResourceHistory?) {
        guard let history, let context, history.configuration == context.configuration,
              history.receipt.scope == context.owner,
              history.receipt.effectReceipt.recordedAt.timeIntervalSince1970.isFinite else { return }
        if let prior = self.history, prior.receipt.operation == history.receipt.operation,
           prior.receipt.effectID == history.receipt.effectID {
            guard prior.receipt.certainty != .confirmed,
                  prior.receipt.effectReceipt.recordedAt <= history.receipt.effectReceipt.recordedAt else { return }
        }
        self.history = history
    }

    var canSelect: Bool { isCurrentInventory(panel) }

    var observedAssociationGroups: [PortalAppGroupDescriptor] {
        guard canSelect, case .appID(let appID) = selected,
              let groups = accepted[.appGroup] else { return [] }
        let linked = Set(appID.appGroupKeys)
        return groups.resources.compactMap { resource in
            guard case .appGroup(let group) = resource, !linked.contains(group.key) else { return nil }
            return group
        }
    }

    private func isCurrentInventory(_ expected: UUID) -> Bool {
        guard phase == .current, let active = acceptedScene else { return false }
        return isCurrent(expected, scene: active, checkCancellation: false)
    }

    private func isCurrent(_ expected: UUID, scene current: IdentityDecisionScene,
                           checkCancellation: Bool = true) -> Bool {
        visible && panel == expected && scene() == current && (!checkCancellation || !Task.isCancelled)
    }

    private func accept(_ page: PortalSnapshot) throws {
        if let prior = accepted[kind], page.revision.rawValue < prior.revision.rawValue {
            throw PortalScreenIssue.stale
        }
        try scan?.append(page)
        guard let scan else { throw PortalScreenIssue.stale }
        if scan.next != nil {
            stagedResources = inventory == nil ? scan.resources : []
            phase = .more
            read = nil
            return
        }
        let observation = PortalInventory(revision: scan.revision, fetchedAt: scan.fetchedAt, resources: scan.resources)
        if let prior = accepted[kind], observation.revision == prior.revision, observation != prior {
            throw PortalScreenIssue.invalid
        }
        let selectedKey = selected?.key
        accepted[kind] = observation
        inventory = observation
        selected = selectedKey.flatMap { key in observation.resources.first(where: { $0.key == key }) }
        self.scan = nil
        stagedResources = []
        phase = .current
        read = nil
    }

    private func fail(_ error: any Error, expected: UUID, scene: IdentityDecisionScene) {
        guard isCurrent(expected, scene: scene, checkCancellation: false) else { return }
        scan = nil
        stagedResources = []
        phase = .failed(PortalScreenIssue(error))
        read = nil
    }

    private func invalidatePanel() {
        panel = UUID()
        selection = UUID()
        read?.cancel()
        read = nil
        scan = nil
        stagedResources = []
        preview = nil
    }
}
