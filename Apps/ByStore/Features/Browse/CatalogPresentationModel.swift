import Combine
import Foundation
import ByStoreDomain

enum CatalogSort: String, CaseIterable, Hashable, Sendable {
    case feed, name, developer, recentlyUpdated

    var title: String {
        switch self {
        case .feed: String(localized: "Default")
        case .name: String(localized: "Name")
        case .developer: String(localized: "Developer")
        case .recentlyUpdated: String(localized: "Last Updated")
        }
    }
}

struct CatalogCategory: Hashable, Sendable, Identifiable {
    let id: CatalogText
    let name: CatalogText
}

struct CatalogBrowseCriteria: Hashable, Sendable, CustomStringConvertible {
    var search: CatalogText?
    var source: SourceID?
    var category: CatalogText?
    var sort: CatalogSort = .feed

    var description: String { "CatalogBrowseCriteria(<redacted>)" }
}

struct CatalogBrowseContext: Hashable, Sendable, CustomStringConvertible {
    let scope: Scope
    let generations: ContextGenerations
    let configuration: ConfigSnapshotID
    let registryGeneration: SourceGeneration
    let operatingSystem: CatalogOSVersion
    let platform: ReleasePlatformID

    init(scope: Scope, generations: ContextGenerations, configuration: ConfigSnapshotID,
         registryGeneration: SourceGeneration, operatingSystem: CatalogOSVersion,
         platform: ReleasePlatformID) throws {
        let installation = try Scope(installationID: scope.installationID)
        guard scope.sourceID == nil, scope.appID == nil, configuration.scope == installation,
              configuration.schemaVersion == SettingSchema.v1Version else { throw CatalogScreenIssue.stale }
        self.scope = scope
        self.generations = generations
        self.configuration = configuration
        self.registryGeneration = registryGeneration
        self.operatingSystem = operatingSystem
        self.platform = platform
    }

    func request(source: CatalogRevision? = nil, application: SourceApplicationKey? = nil,
                 operation: OperationIdentity, deadline: MonotonicDeadline) throws -> CatalogRequestContext {
        let exactScope = try Scope(installationID: scope.installationID, accountID: scope.accountID,
            teamID: scope.teamID, deviceID: scope.deviceID, appID: application.map(ApplicationScopeID.catalog),
            sourceID: source?.sourceID)
        return CatalogRequestContext(operation: operation, scope: exactScope, generations: generations,
            sourceGeneration: source?.sourceGeneration ?? registryGeneration, deadline: deadline)
    }

    var description: String { "CatalogBrowseContext(<redacted>)" }
}

struct CatalogBrowseRequest: Hashable, Sendable, CustomStringConvertible {
    let context: CatalogBrowseContext
    let criteria: CatalogBrowseCriteria
    let operation: OperationIdentity
    let deadline: MonotonicDeadline

    var description: String { "CatalogBrowseRequest(<redacted>)" }
}

/// Metadata and policy delivered by the M09 composition for a single source.
struct CatalogBrowseSource: Hashable, Sendable, Identifiable, CustomStringConvertible {
    let name: CatalogText
    let trust: SourceTrustChoice
    let observation: CatalogObservation
    let responseCachingDisabled: Bool
    let sourceRevision: UInt64?

    init(name: CatalogText, trust: SourceTrustChoice, observation: CatalogObservation,
         responseCachingDisabled: Bool, sourceRevision: UInt64? = nil) {
        self.name = name
        self.trust = trust
        self.observation = observation
        self.responseCachingDisabled = responseCachingDisabled
        self.sourceRevision = sourceRevision
    }

    var id: SourceID { observation.sourceID }
    var description: String { "CatalogBrowseSource(<redacted>)" }
}

/// The owner supplies already ordered query results and collections. This value checks identity
/// correspondence for presentation and carries no storage, filtering or ranking policy.
struct CatalogBrowseSnapshot: Sendable, CustomStringConvertible {
    let request: CatalogBrowseRequest
    let sources: [CatalogBrowseSource]
    let categories: [CatalogCategory]
    let applications: [SourceApplication]
    let featured: [SourceApplicationKey]
    let recentlyUpdated: [SourceApplicationKey]
    private let applicationsByKey: [SourceApplicationKey: SourceApplication]
    private let sourcesByID: [SourceID: CatalogBrowseSource]

    init(request: CatalogBrowseRequest, sources: [CatalogBrowseSource], categories: [CatalogCategory],
         applications: [SourceApplication], featured: [SourceApplicationKey] = [],
         recentlyUpdated: [SourceApplicationKey] = []) throws {
        let sourceIDs = Set(sources.map(\.id))
        let appKeys = Set(applications.map(\.key))
        guard sources.count == sourceIDs.count, categories.count == Set(categories.map(\.id)).count,
              applications.count == appKeys.count,
              Set(applications.map(\.id)).count == applications.count,
              featured.count == Set(featured).count, recentlyUpdated.count == Set(recentlyUpdated).count,
              Set(featured).isSubset(of: appKeys), Set(recentlyUpdated).isSubset(of: appKeys) else {
            throw CatalogScreenIssue.invalid
        }
        let sourceIndex = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        guard applications.allSatisfy({ app in
            guard let source = sourceIndex[app.key.sourceID] else { return false }
            return source.trust != .blocked && source.observation.lastGoodRevision == app.revision
                && (request.criteria.source.map { $0 == source.id } ?? true)
        }) else { throw CatalogScreenIssue.invalid }
        self.request = request
        self.sources = sources
        self.categories = categories
        self.applications = applications
        self.featured = featured
        self.recentlyUpdated = recentlyUpdated
        self.sourcesByID = sourceIndex
        self.applicationsByKey = Dictionary(uniqueKeysWithValues: applications.map { ($0.key, $0) })
    }

    func application(_ key: SourceApplicationKey) -> SourceApplication? { applicationsByKey[key] }
    func source(_ id: SourceID) -> CatalogBrowseSource? { sourcesByID[id] }

    func validateRevisions(after previous: Self?) throws {
        guard let previous else { return }
        for source in sources {
            guard let before = previous.source(source.id)?.observation.lastGoodRevision else { continue }
            guard let after = source.observation.lastGoodRevision else { throw CatalogScreenIssue.incomplete }
            try after.validateFollowing(before)
        }
        for app in applications {
            if let before = previous.application(app.key), before.revision == app.revision, before != app {
                throw CatalogScreenIssue.invalid
            }
        }
    }

    var description: String { "CatalogBrowseSnapshot(<redacted>)" }
}

private extension CatalogRevision {
    func validateFollowing(_ prior: CatalogRevision) throws {
        guard sourceID == prior.sourceID, sourceGeneration.rawValue >= prior.sourceGeneration.rawValue else {
            throw CatalogScreenIssue.stale
        }
        if sourceGeneration == prior.sourceGeneration {
            guard revision >= prior.revision else { throw CatalogScreenIssue.stale }
            if revision == prior.revision, self != prior { throw CatalogScreenIssue.invalid }
        }
    }
}

enum CatalogScreenIssue: Error, Equatable, Sendable {
    case invalid, stale, offline, unavailable, expired, refused, cancelled, storage, incomplete, unverified, failed

    init(_ error: any Error) {
        if let issue = error as? Self { self = issue; return }
        if error is CancellationError { self = .cancelled; return }
        guard let failure = error as? Failure else { self = .failed; return }
        switch failure.code {
        case .invalidInput, .integrityFailure: self = .invalid
        case .staleGeneration: self = .stale
        case .transportFailure: self = .offline
        case .unavailable: self = .unavailable
        case .deadlineExceeded: self = .expired
        case .userRejected: self = .refused
        case .cancelled: self = .cancelled
        case .persistenceFailure: self = .storage
        case .partialEffect: self = .incomplete
        case .unknownOutcome: self = .unverified
        default: self = .failed
        }
    }

    var message: String {
        switch self {
        case .invalid: String(localized: "The catalog returned invalid data or the input could not be accepted.")
        case .stale: String(localized: "The catalog changed. Refresh before choosing again.")
        case .offline: String(localized: "The source could not be reached. You may be offline.")
        case .unavailable: String(localized: "The catalog owner could not provide this information.")
        case .expired: String(localized: "The request expired.")
        case .refused: String(localized: "The request was declined.")
        case .cancelled: String(localized: "The request was cancelled.")
        case .storage: String(localized: "The catalog owner could not access its records.")
        case .incomplete: String(localized: "The catalog operation reported a partial outcome.")
        case .unverified: String(localized: "The outcome is unverified. Review the original operation before trying again.")
        case .failed: String(localized: "The catalog request could not be completed.")
        }
    }
}

enum CatalogReadPhase: Equatable {
    case inactive, loading, ready, failed(CatalogScreenIssue)
}

enum CatalogActionStatus: Equatable, CustomStringConvertible {
    case idle, awaitingChoice, contactingOwner, added(SourceID), removed(SourceRemovalReceipt), refreshed(CatalogRevision)
    case failed(CatalogScreenIssue), reconcile(CatalogScreenIssue)

    var description: String { "CatalogActionStatus(<redacted>)" }

    var blocksMutation: Bool {
        switch self {
        case .awaitingChoice, .contactingOwner, .reconcile: true
        default: false
        }
    }
}

enum CatalogDecisionDisclosure: Hashable, Sendable, CustomStringConvertible {
    case add(origin: String, trust: SourceTrustChoice)
    case remove(CatalogText)
    case visitExternal(origin: String)

    var title: String {
        switch self {
        case .add: String(localized: "Add source")
        case .remove: String(localized: "Remove source")
        case .visitExternal: String(localized: "Open external link")
        }
    }

    var details: [String] {
        switch self {
        case .add(let origin, let trust):
            [origin, trust == .metadataAndReleaseSelection ? String(localized: "Allow metadata and release selection.") : String(localized: "Allow metadata only."),
             String(localized: "Source consent does not verify a publisher.")]
        case .remove(let name):
            [name.value, String(localized: "Installed apps stay installed. They can no longer receive automatic updates from this source."),
             String(localized: "An already selected release remains bound to its original download.")]
        case .visitExternal(let origin):
            [origin, String(localized: "This opens a web destination outside byStore.")]
        }
    }

    var description: String { "CatalogDecisionDisclosure(<redacted>)" }

    var isDestructive: Bool {
        if case .remove = self { return true }
        return false
    }
}

struct CatalogBrowseAccess: Sendable {
    let catalog: any CatalogPort
    let read: @Sendable (CatalogBrowseRequest) async throws -> CatalogBrowseSnapshot
    let downloadIdentity: @Sendable (ReleaseDescriptor, CatalogRequestContext) throws -> DownloadIdentity
    let clock: any MonotonicClock
    let deadline: @Sendable () throws -> MonotonicDeadline
    let prepareRemoval: (@Sendable (CatalogRequestContext, UInt64) async throws -> CatalogRemovalAdmission)?

    init(catalog: any CatalogPort, read: @escaping @Sendable (CatalogBrowseRequest) async throws -> CatalogBrowseSnapshot,
         downloadIdentity: @escaping @Sendable (ReleaseDescriptor, CatalogRequestContext) throws -> DownloadIdentity,
         clock: any MonotonicClock, deadline: @escaping @Sendable () throws -> MonotonicDeadline,
         prepareRemoval: (@Sendable (CatalogRequestContext, UInt64) async throws -> CatalogRemovalAdmission)? = nil) {
        self.catalog = catalog
        self.read = read
        self.downloadIdentity = downloadIdentity
        self.clock = clock
        self.deadline = deadline
        self.prepareRemoval = prepareRemoval
    }
}

typealias CatalogDecisionRequest = @MainActor @Sendable (
    DecisionRequest, CatalogDecisionDisclosure, IdentityDecisionScene, IdentityDecisionValidity
) async throws -> DecisionAnswer

enum CatalogReleaseRestriction: Equatable {
    case previousObservation, sourceTrust, platform, operatingSystem, protectedOrigin

    var message: String {
        switch self {
        case .previousObservation: String(localized: "Refresh this source before selecting a release.")
        case .sourceTrust: String(localized: "Release selection requires separate approval from the catalog owner.")
        case .platform: String(localized: "This release is for a different platform.")
        case .operatingSystem: String(localized: "This release does not support the selected OS version.")
        case .protectedOrigin: String(localized: "This release needs separate approval for its HTTP origin.")
        }
    }
}

struct CatalogApplicationPresentation: Hashable, Identifiable {
    let id = UUID()
    let key: SourceApplicationKey
}

@MainActor
final class CatalogPresentationModel: ObservableObject {
    @Published private(set) var context: CatalogBrowseContext?
    @Published private(set) var criteria = CatalogBrowseCriteria()
    @Published private(set) var searchText = ""
    @Published private(set) var searchIssue: SearchIssue?

    enum SearchIssue: Equatable { case tooLong, invalidText }
    @Published private(set) var phase: CatalogReadPhase = .inactive
    @Published private(set) var snapshot: CatalogBrowseSnapshot?
    @Published private(set) var applicationPresentation: CatalogApplicationPresentation?
    @Published private(set) var releasePhase: CatalogReadPhase = .inactive
    @Published private(set) var releases: [ReleaseDescriptor] = []
    @Published private(set) var track: ReleaseTrackID?
    @Published private(set) var tracks: [ReleaseTrackID] = []
    @Published private var frozenSelection: FrozenSelection?
    @Published private(set) var selectingRelease: ReleaseID?
    @Published private(set) var preview: SourceCandidate?
    @Published private(set) var previewPhase: CatalogReadPhase = .inactive
    @Published private(set) var actionStatus: CatalogActionStatus = .idle

    private struct FrozenSelection {
        let release: ReleaseDescriptor
        let spec: AcquisitionSpec
    }

    private struct Lifetime: Equatable {
        let scope: UUID
        let scene: IdentityDecisionScene
    }

    private let access: CatalogBrowseAccess?
    private let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    private let decide: CatalogDecisionRequest?
    private var scopeEpoch = UUID()
    private var activeScene: IdentityDecisionScene?
    private var browseToken = UUID()
    private var detailsToken = UUID()
    private var previewToken = UUID()
    private var actionToken = UUID()
    private var browseTask: Task<Void, Never>?
    private var detailsTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?
    private var selectionTask: Task<Void, Never>?
    private var decisionValidity: IdentityDecisionValidity?

    init(access: CatalogBrowseAccess?, scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?,
         decide: CatalogDecisionRequest?) {
        self.access = access
        self.scene = scene
        self.decide = decide
    }

    var frozen: AcquisitionSpec? { frozenSelection?.spec }
    func isFrozen(_ release: ReleaseDescriptor) -> Bool { frozenSelection?.release == release }

    var selected: SourceApplicationKey? { applicationPresentation?.key }
    var selectedApplication: SourceApplication? { selected.flatMap { snapshot?.application($0) } }
    var hasDecisionPresenter: Bool { decide != nil }

    private var lifetime: Lifetime? {
        guard let activeScene, activeScene == scene() else { return nil }
        return Lifetime(scope: scopeEpoch, scene: activeScene)
    }

    private func isCurrent(_ expected: Lifetime) -> Bool { lifetime == expected && !Task.isCancelled }

    @discardableResult
    func appear(_ context: CatalogBrowseContext?) -> Task<Void, Never>? {
        let changed = self.context != context
        if changed {
            disappear()
            scopeEpoch = UUID()
            self.context = context
            criteria = CatalogBrowseCriteria()
            searchText = ""
            searchIssue = nil
            snapshot = nil
            frozenSelection = nil
            actionToken = UUID()
            actionTask = nil
            actionStatus = .idle
        }
        guard changed || activeScene == nil || activeScene != scene() else { return nil }
        activeScene = scene()
        return reload()
    }

    func disappear() {
        activeScene = nil
        retireBrowse()
        closeApplication()
        clearPreview()
        phase = .inactive
    }

    private func retireBrowse() {
        browseToken = UUID()
        browseTask?.cancel()
        browseTask = nil
    }

    @discardableResult
    func query(_ next: CatalogBrowseCriteria) -> Task<Void, Never>? {
        guard lifetime != nil, next != criteria else { return nil }
        criteria = next
        return reload()
    }

    func searchAction() -> @MainActor (String) -> Void {
        let current = lifetime
        return { [weak self] text in
            guard let self, let current, self.isCurrent(current), text != self.searchText else { return }
            self.updateSearch(text)
        }
    }

    private func updateSearch(_ text: String) {
        searchText = text
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let search = try? CatalogText(trimmed)
        let wasInvalid = searchIssue != nil
        guard trimmed.isEmpty || search != nil else {
            searchIssue = trimmed.utf8.count > CatalogText.maximumUTF8Count ? .tooLong : .invalidText
            retireBrowse()
            phase = .inactive
            return
        }
        searchIssue = nil
        var next = criteria
        next.search = trimmed.isEmpty ? nil : search
        if next != criteria {
            query(next)
        } else if wasInvalid {
            reload()
        }
    }

    func queryAction() -> @MainActor (CatalogBrowseCriteria) -> Void {
        let current = lifetime
        return { [weak self] criteria in
            guard let self, let current, self.isCurrent(current) else { return }
            self.query(criteria)
        }
    }

    func reloadAction() -> @MainActor () -> Void {
        let current = lifetime
        let token = browseToken
        return { [weak self] in
            guard let self, let current, self.isCurrent(current), self.browseToken == token else { return }
            self.reload()
        }
    }

    @discardableResult
    func reload() -> Task<Void, Never>? {
        retireBrowse()
        guard searchIssue == nil else { return nil }
        guard let access, let current = lifetime, let context else {
            phase = .failed(.unavailable)
            return nil
        }
        phase = .loading
        let token = browseToken
        let criteria = criteria
        let task = Task { @MainActor [weak self] in
            guard let self, self.isCurrent(current), self.browseToken == token else { return }
            do {
                let request = CatalogBrowseRequest(context: context, criteria: criteria, operation: Self.operation(),
                    deadline: try access.deadline())
                try Self.check(request.deadline, clock: access.clock)
                let result = try await access.read(request)
                guard self.isCurrent(current), self.browseToken == token else { return }
                try Self.check(request.deadline, clock: access.clock)
                guard result.request == request else { throw CatalogScreenIssue.stale }
                try result.validateRevisions(after: self.snapshot)
                try self.validateVisibility(in: result)
                let preceding = self.selectedApplication
                self.snapshot = result
                self.phase = .ready
                if let preceding {
                    if let replacement = result.application(preceding.key) {
                        if replacement.revision != preceding.revision {
                            self.loadApplication(replacement.key, track: self.track)
                        }
                    } else { self.closeApplication() }
                }
            } catch {
                guard self.isCurrent(current), self.browseToken == token else { return }
                self.phase = .failed(CatalogScreenIssue(error))
            }
        }
        browseTask = task
        return task
    }

    private func validateVisibility(in result: CatalogBrowseSnapshot) throws {
        switch actionStatus {
        case .added(let id):
            guard result.source(id) != nil else { throw CatalogScreenIssue.stale }
        case .removed(let receipt):
            if let source = result.source(receipt.sourceID) {
                guard let revision = source.observation.lastGoodRevision,
                      revision.revision > receipt.removalRevision else { throw CatalogScreenIssue.stale }
            }
        case .refreshed(let revision):
            guard let observed = result.source(revision.sourceID)?.observation.lastGoodRevision else {
                throw CatalogScreenIssue.stale
            }
            try observed.validateFollowing(revision)
        default: break
        }
    }

    func applicationAction(_ key: SourceApplicationKey) -> @MainActor () -> Void {
        let current = lifetime
        let token = browseToken
        return { [weak self] in
            guard let self, let current, self.isCurrent(current), self.browseToken == token else { return }
            self.loadApplication(key)
        }
    }

    @discardableResult
    func loadApplication(_ key: SourceApplicationKey, track: ReleaseTrackID? = nil) -> Task<Void, Never>? {
        guard let current = lifetime, let context, let access, let app = snapshot?.application(key) else { return nil }
        let changed = selected != key || self.track != track
        retireDetails()
        if changed { releases = [] }
        if selected != key {
            applicationPresentation = CatalogApplicationPresentation(key: key)
            tracks = []
        }
        self.track = track
        releasePhase = .loading
        let token = detailsToken
        let task = Task { @MainActor [weak self] in
            guard let self, self.isCurrent(current), self.detailsToken == token else { return }
            do {
                let deadline = try access.deadline()
                try Self.check(deadline, clock: access.clock)
                let query = try ReleaseQuery(sourceApplication: key, channel: track, targetOS: context.operatingSystem,
                    platform: context.platform, catalogRevision: app.revision,
                    context: context.request(source: app.revision, application: key, operation: Self.operation(), deadline: deadline))
                let result = try await access.catalog.releases(query)
                guard self.isCurrent(current), self.detailsToken == token else { return }
                try Self.check(deadline, clock: access.clock)
                guard result.count <= Int(query.limit), Set(result.map(\.id)).count == result.count,
                      Set(result.map(\.key)).count == result.count,
                      result.allSatisfy({ release in
                          release.key.sourceApplication == key && release.sourceAppID == app.id
                              && release.catalogRevision == app.revision
                              && (track.map { $0 == release.key.trackID } ?? true)
                      }) else { throw CatalogScreenIssue.invalid }
                self.releases = result
                if track == nil {
                    var seen: Set<ReleaseTrackID> = []
                    self.tracks = result.map(\.key.trackID).filter { seen.insert($0).inserted }
                }
                self.releasePhase = .ready
            } catch {
                guard self.isCurrent(current), self.detailsToken == token else { return }
                self.releasePhase = .failed(CatalogScreenIssue(error))
            }
        }
        detailsTask = task
        return task
    }

    func openNewsApplication(_ query: ReleaseQuery) async -> Bool {
        guard let current = lifetime, let context, query.context.scope.installationID == context.scope.installationID,
              query.context.generations == context.generations, query.platform == context.platform,
              query.targetOS == context.operatingSystem else { return false }
        let key = query.sourceApplication
        if snapshot?.application(key) == nil {
            criteria = CatalogBrowseCriteria()
            searchText = ""
            searchIssue = nil
            await reload()?.value
        }
        guard isCurrent(current), snapshot?.application(key)?.revision == query.catalogRevision else { return false }
        return loadApplication(key) != nil
    }

    func trackAction() -> @MainActor (ReleaseTrackID?) -> Void {
        let token = detailsToken
        let current = lifetime
        return { [weak self] track in
            guard let self, let current, self.isCurrent(current), self.detailsToken == token,
                  let key = self.selected, self.track != track else { return }
            self.loadApplication(key, track: track)
        }
    }

    func mediaPresentation(for presentation: CatalogApplicationPresentation) -> AppMediaPresentation? {
        guard applicationPresentation == presentation, let lifetime, let context, let app = selectedApplication,
              let source = snapshot?.source(app.key.sourceID), source.trust != .blocked else { return nil }
        return AppMediaPresentation(id: presentation.id, scene: lifetime.scene, context: context,
            application: app, releases: releases.filter { $0.catalogRevision == app.revision },
            trust: source.trust, isCurrent: phase == .ready && source.observation.freshness == .current)
    }

    func closeApplication() {
        retireDetails()
        applicationPresentation = nil
        track = nil
        tracks = []
        releasePhase = .inactive
        releases = []
    }

    func closeApplication(_ presentation: CatalogApplicationPresentation) {
        guard applicationPresentation == presentation else { return }
        closeApplication()
    }

    private func retireDetails() {
        detailsToken = UUID()
        detailsTask?.cancel()
        selectionTask?.cancel()
        detailsTask = nil
        selectionTask = nil
        selectingRelease = nil
    }

    func restriction(for release: ReleaseDescriptor) -> CatalogReleaseRestriction? {
        guard let context, lifetime != nil, phase == .ready, releasePhase == .ready,
              let app = selectedApplication, app.revision == release.catalogRevision,
              let source = snapshot?.source(app.key.sourceID), source.observation.freshness == .current else {
            return .previousObservation
        }
        guard source.trust == .metadataAndReleaseSelection else { return .sourceTrust }
        guard release.key.platform == context.platform else { return .platform }
        guard release.operatingSystems.contains(context.operatingSystem) else { return .operatingSystem }
        guard release.artifactURL.scheme?.lowercased() == "https" else { return .protectedOrigin }
        return nil
    }

    func selectAction(_ release: ReleaseDescriptor) -> @MainActor () -> Task<Void, Never>? {
        let token = detailsToken
        let current = lifetime
        return { [weak self] in
            guard let self, let access = self.access, let current, self.isCurrent(current),
                  self.detailsToken == token, self.selectionTask == nil, self.releases.contains(release),
                  self.restriction(for: release) == nil,
                  let context = self.context, let app = self.selectedApplication else { return nil }
            self.selectingRelease = release.id
            let task = Task { @MainActor [weak self] in
                guard let self, self.detailsToken == token else { return }
                defer {
                    if self.detailsToken == token {
                        self.selectionTask = nil
                        self.selectingRelease = nil
                    }
                }
                guard self.isCurrent(current) else { return }
                do {
                    let request = try context.request(source: app.revision, application: app.key,
                        operation: Self.operation(), deadline: access.deadline())
                    let target = try TargetCompatibility(sourceApplication: app.key, operatingSystem: context.operatingSystem,
                        platform: context.platform, catalogRevision: app.revision, context: request,
                        download: access.downloadIdentity(release, request))
                    try Self.check(request.deadline, clock: access.clock)
                    let selected = try await access.catalog.select(release.id, target: target)
                    guard self.isCurrent(current), self.detailsToken == token,
                          self.restriction(for: release) == nil else { return }
                    guard selected == (try release.select(for: target, at: access.clock.now())) else {
                        throw CatalogScreenIssue.invalid
                    }
                    self.frozenSelection = FrozenSelection(release: release, spec: selected)
                } catch {
                    guard self.isCurrent(current), self.detailsToken == token else { return }
                    self.releasePhase = .failed(CatalogScreenIssue(error))
                }
            }
            self.selectionTask = task
            return task
        }
    }

    func clearPreview() {
        previewToken = UUID()
        previewTask?.cancel()
        previewTask = nil
        preview = nil
        previewPhase = .inactive
        if decisionValidity != nil {
            decisionValidity?.invalidate()
            decisionValidity = nil
            actionToken = UUID()
            actionTask?.cancel()
            actionTask = nil
            actionStatus = .idle
        }
    }

    @discardableResult
    func previewSource(_ input: String) -> Task<Void, Never>? {
        guard let access, let context, let current = lifetime, !actionStatus.blocksMutation else { return nil }
        clearPreview()
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard input.utf8.count <= SourceURLIdentity.maximumURLUTF8Count, let url = URL(string: input) else {
            previewPhase = .failed(.invalid)
            return nil
        }
        previewPhase = .loading
        let token = previewToken
        let task = Task { @MainActor [weak self] in
            guard let self, self.isCurrent(current), self.previewToken == token else { return }
            do {
                let deadline = try access.deadline()
                try Self.check(deadline, clock: access.clock)
                let request = try context.request(operation: Self.operation(), deadline: deadline)
                let normalized = try access.catalog.normalize(url)
                let result = try await access.catalog.preview(SourceInput(url: url, context: request))
                guard self.isCurrent(current), self.previewToken == token else { return }
                try Self.check(deadline, clock: access.clock)
                guard result.requestIdentity == normalized, result.context == request else { throw CatalogScreenIssue.stale }
                self.preview = result
                self.previewPhase = .ready
            } catch {
                guard self.isCurrent(current), self.previewToken == token else { return }
                self.previewPhase = .failed(CatalogScreenIssue(error))
            }
        }
        previewTask = task
        return task
    }

    func addAction(_ candidate: SourceCandidate, trust: SourceTrustChoice) -> @MainActor () -> Task<Void, Never>? {
        let token = previewToken
        let current = lifetime
        return { [weak self] in
            guard let self, let current, let access = self.access, self.isCurrent(current), self.previewToken == token,
                  self.preview == candidate, candidate.validation.isAdmissible, trust != .blocked,
                  let origin = Self.displayOrigin(candidate.finalIdentity) else { return nil }
            return self.perform(.add(origin: origin, trust: trust), context: candidate.context, admit: { [weak self] in
                self?.previewToken == token && self?.preview == candidate
            }) { decision in
                let consent = try SourceConsent(decisionID: decision, candidate: candidate, trustChoice: trust,
                    context: candidate.context, expiresAt: candidate.context.deadline)
                return .added(try await access.catalog.add(candidate, consent: consent))
            }
        }
    }

    func removeAction(_ source: CatalogBrowseSource) -> @MainActor () -> Task<Void, Never>? {
        let current = lifetime
        let token = browseToken
        return { [weak self] in
            guard let self, let access = self.access, let context = self.context, let current, self.isCurrent(current),
                  self.browseToken == token, self.phase == .ready, self.snapshot?.source(source.id) == source,
                  let revision = source.observation.lastGoodRevision else { return nil }
            do {
                let request = try context.request(source: revision, operation: Self.operation(), deadline: access.deadline())
                let expected = source.sourceRevision ?? revision.revision
                let prepare: (@Sendable () async throws -> CatalogRemovalAdmission)? = access.prepareRemoval.map { prepare in
                    { @Sendable in
                        let plan = try await prepare(request, expected)
                        return CatalogRemovalAdmission(decision: plan.decision) { answer in
                            let receipt = try await plan.finish(answer)
                            guard receipt.sourceID == source.id, receipt.previousRevision == expected else {
                                throw CatalogScreenIssue.unverified
                            }
                            return receipt
                        }
                    }
                }
                return self.perform(.remove(source.name), context: request, prepareRemoval: prepare, admit: { [weak self] in
                    self?.browseToken == token && self?.snapshot?.source(source.id) == source
                }) { _ in
                    let receipt = try await access.catalog.remove(source.id, expectedRevision: expected)
                    guard receipt.sourceID == source.id, receipt.previousRevision == expected else {
                        throw CatalogScreenIssue.unverified
                    }
                    return .removed(receipt)
                }
            } catch { self.actionStatus = .failed(CatalogScreenIssue(error)); return nil }
        }
    }

    func refreshAction(_ source: CatalogBrowseSource) -> @MainActor () -> Task<Void, Never>? {
        let current = lifetime
        let token = browseToken
        return { [weak self] in
            guard let self, let access = self.access, let context = self.context, let current, self.isCurrent(current),
                  self.browseToken == token, self.snapshot?.source(source.id) == source,
                  let revision = source.observation.lastGoodRevision else { return nil }
            do {
                let request = try context.request(source: revision, operation: Self.operation(), deadline: access.deadline())
                let policy = try FetchPolicy(context: request, expectedRevision: source.sourceRevision ?? revision.revision,
                    responseCachingDisabled: source.responseCachingDisabled)
                return self.perform(nil, context: request, admit: { [weak self] in
                    self?.browseToken == token && self?.snapshot?.source(source.id) == source
                }) { _ in
                    let update = try await access.catalog.refresh(source.id, policy: policy)
                    do { try update.validateFollowing(revision) }
                    catch { throw CatalogScreenIssue.unverified }
                    return .refreshed(update)
                }
            } catch { self.actionStatus = .failed(CatalogScreenIssue(error)); return nil }
        }
    }

    private func perform(_ disclosure: CatalogDecisionDisclosure?, context: CatalogRequestContext,
                         prepareRemoval: (@Sendable () async throws -> CatalogRemovalAdmission)? = nil,
                         admit: @escaping @MainActor () -> Bool,
                         run: @escaping @Sendable (DecisionID) async throws -> CatalogActionStatus) -> Task<Void, Never>? {
        guard let access, let current = lifetime, !actionStatus.blocksMutation, actionTask == nil else { return nil }
        guard disclosure == nil || decide != nil else { actionStatus = .failed(.unavailable); return nil }
        let token = UUID()
        actionToken = token
        let validity = IdentityDecisionValidity()
        let decisionID = DecisionID(rawValue: UUID())
        if disclosure != nil {
            decisionValidity = validity
            actionStatus = .awaitingChoice
        } else { actionStatus = .contactingOwner }
        let task = Task { @MainActor [weak self] in
            guard let self, self.actionToken == token else { return }
            var ownerCalled = false
            defer {
                if self.actionToken == token {
                    self.actionTask = nil
                    self.decisionValidity = nil
                }
            }
            do {
                guard self.isCurrent(current) else { throw CatalogScreenIssue.cancelled }
                try Self.check(context.deadline, clock: access.clock)
                let removal = try await prepareRemoval?()
                guard self.isCurrent(current), self.actionToken == token, admit() else {
                    throw CatalogScreenIssue.stale
                }
                var approval: DecisionAnswer?
                if let disclosure, let decide = self.decide {
                    let request = try removal?.decision ?? DecisionRequest(id: decisionID, operationID: context.operation.operationID,
                        attemptID: context.operation.attemptID, generations: context.generations, deadline: context.deadline,
                        choices: [.approve, .reject])
                    let answer = try await decide(request, disclosure, current.scene, validity)
                    guard self.isCurrent(current), self.actionToken == token, validity.isCurrent else {
                        throw CatalogScreenIssue.cancelled
                    }
                    try Self.check(context.deadline, clock: access.clock)
                    guard try request.validate(answer, in: DecisionValidationContext(operationID: request.operationID,
                        attemptID: request.attemptID, generations: context.generations), at: access.clock.now()) == .approve else {
                        throw CatalogScreenIssue.refused
                    }
                    approval = answer
                }
                guard self.isCurrent(current), self.actionToken == token, admit() else {
                    throw CatalogScreenIssue.stale
                }
                self.decisionValidity = nil
                self.actionStatus = .contactingOwner
                ownerCalled = true
                let result = if let removal, let approval {
                    CatalogActionStatus.removed(try await removal.finish(approval))
                } else {
                    try await run(decisionID)
                }
                guard self.scopeEpoch == current.scope, self.actionToken == token else { return }
                self.actionStatus = result
                if case .added = result { self.clearPreview() }
                if case .removed(let receipt) = result, self.criteria.source == receipt.sourceID {
                    self.criteria.source = nil
                }
                if self.isCurrent(current) { self.reload() }
            } catch {
                guard self.scopeEpoch == current.scope, self.actionToken == token else { return }
                let issue = error is DecisionValidationError ? CatalogScreenIssue.stale : CatalogScreenIssue(error)
                let certainty = (error as? Failure)?.effectCertainty
                if ownerCalled, disclosure == nil {
                    self.retireBrowse()
                    self.phase = .failed(issue)
                }
                if ownerCalled && (certainty == .unknown || certainty == .partial
                    || [CatalogScreenIssue.incomplete, .unverified, .offline, .expired, .cancelled].contains(issue)) {
                    self.actionStatus = .reconcile(issue)
                } else { self.actionStatus = .failed(issue) }
            }
        }
        actionTask = task
        return task
    }

    nonisolated static func displayOrigin(_ identity: SourceURLIdentity) -> String? {
        guard let url = identity.requestURL, let host = url.host, let scheme = url.scheme else { return nil }
        return scheme + "://" + host + (url.port.map { ":" + String($0) } ?? "")
    }

    private static func operation() -> OperationIdentity {
        OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID()))
    }

    private static func check(_ deadline: MonotonicDeadline, clock: any MonotonicClock) throws {
        try Task.checkCancellation()
        guard !deadline.isExpired(at: clock.now()) else { throw CatalogScreenIssue.expired }
    }
}
