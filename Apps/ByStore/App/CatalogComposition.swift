import Foundation
@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows

struct CatalogRemovalAdmission: Sendable {
    let decision: DecisionRequest
    let finish: @Sendable (DecisionAnswer) async throws -> SourceRemovalReceipt
}

/// A live, explicitly selected catalog handoff. Historical releases alone cannot construct it.
struct FrozenCatalogIngress: Sendable, CustomDebugStringConvertible {
    let spec: AcquisitionSpec
    let release: ReleaseDescriptor

    fileprivate init(spec: AcquisitionSpec, release: ReleaseDescriptor) {
        self.spec = spec
        self.release = release
    }

    var debugDescription: String { "FrozenCatalogIngress(<redacted>)" }
}

/// The app supplies scope and transport to M09. The catalog repository remains the authority
/// for the source registry, published revisions and immutable release selections.
actor CatalogComposition: CatalogPort {
    typealias SourceConfiguration = @Sendable (CatalogSourceRecord, CatalogRequestContext) async throws -> M09SourceOverrides
    typealias InstalledKeys = @Sendable (SourceID, CatalogRequestContext) async throws -> Set<SourceApplicationKey>

    nonisolated let context: CatalogBrowseContext
    nonisolated let clock: any MonotonicClock
    private let configuration: any ConfigurationPort
    private let repository: CatalogRepository
    private let sourceConfiguration: SourceConfiguration
    private let installedKeys: InstalledKeys?
    private let admission: SourceAddValidation
    private let refreshes: SourceRefreshAndPerSourceErrors
    private let removal: SourceRemoval
    private var preview: ValidatedSourceAddition?
    private var previewRequest: OperationIdentity?
    private var ingressSelection: AcquisitionSpec?

    init(context: CatalogBrowseContext, clock: any MonotonicClock, configuration: any ConfigurationPort,
         repository: CatalogRepository, sourceConfiguration: @escaping SourceConfiguration,
         fetchPreview: @escaping SourceAddValidation.Fetch, fetchRefresh: @escaping SourceRefreshAndPerSourceErrors.Fetch,
         installedKeys: InstalledKeys? = nil) throws {
        guard context.scope == (try Scope(installationID: context.scope.installationID)),
              context.generations == .init() else { throw composedCatalogFailure(.staleGeneration) }
        self.context = context
        self.clock = clock
        self.configuration = configuration
        self.repository = repository
        self.sourceConfiguration = sourceConfiguration
        self.installedKeys = installedKeys
        admission = SourceAddValidation(installation: context.scope.installationID, clock: clock,
            observe: { try await repository.sourceAdmissionSnapshot(context: $0) }, fetch: fetchPreview,
            publish: { id, url, candidate, consent, expected, batch, corpus in
                try await repository.add(id, originalURL: url, candidate: candidate, consent: consent,
                                         expected: expected, batchID: batch, initialCorpus: corpus)
            })
        let refreshes = SourceRefreshAndPerSourceErrors(installation: context.scope.installationID, clock: clock,
            observe: { try await repository.refreshBaseline($0) }, fetch: fetchRefresh,
            merge: { try await repository.mergeRefresh($0, policy: $1, expected: $2, batchID: $3) },
            confirm: { try await repository.confirmNotModified($0, validators: $1, policy: $2, expected: $3, batchID: $4) },
            recordFailure: { try await repository.recordFailure($0, policy: $1, expected: $2, batchID: $3) })
        self.refreshes = refreshes
        removal = SourceRemoval(installation: context.scope.installationID, clock: clock, observe: { request in
            guard let id = request.scope.sourceID else { throw composedCatalogFailure(.staleGeneration, request) }
            let result = try await repository.removalInventory(id, context: request)
            return .init(source: result.source, revision: result.revision, installedAssociations: result.installed,
                         cacheReferences: result.caches, permitsRemoval: true, inventoryRevision: result.inventoryRevision)
        }, detach: { plan in
            try await repository.remove(plan.sourceID, context: plan.context, expectedSourceRevision: plan.expectedSourceRevision,
                expected: plan.expectedStoreRevision, batchID: plan.batchID, inventoryRevision: plan.inventoryRevision)
        }, reconcile: { plan, request in
            try await repository.reconcileRemoval(plan.sourceID, context: request, expectedSourceRevision: plan.expectedSourceRevision,
                expected: plan.expectedStoreRevision, batchID: plan.batchID)
        }, cancelRefresh: { await refreshes.cancelForRemoval($0, generation: $1) }, retireCache: { reference, request in
            try await repository.retireCacheAfterRemoval(reference, context: request) ? .released : .retainedLease
        })
    }

    nonisolated var access: CatalogBrowseAccess {
        CatalogBrowseAccess(catalog: self, read: { try await self.read($0) }, downloadIdentity: { release, request in
            guard request.scope.appID == .catalog(release.key.sourceApplication),
                  request.sourceGeneration == release.catalogRevision.sourceGeneration else {
                throw composedCatalogFailure(.staleGeneration, request)
            }
            return DownloadIdentity(downloadID: .init(UUID()),
                                    requestFingerprint: .init(digest: release.key.artifactDescriptorDigest.digest))
        }, clock: clock, deadline: { try Self.deadline(self.clock) },
           prepareRemoval: { request, revision in try await self.prepareRemoval(request, revision: revision) })
    }

    nonisolated func normalize(_ input: URL) throws -> SourceURLIdentity {
        try SourceURLIdentity(normalizing: input)
    }

    func preview(_ input: SourceInput) async throws -> SourceCandidate {
        try validate(input.context)
        guard input.context.scope == context.scope else { throw composedCatalogFailure(.staleGeneration, input.context) }
        preview = nil
        previewRequest = input.context.operation
        let global = try await globalConfiguration()
        let policy = try FetchPolicy(context: input.context, expectedRevision: 0,
                                     responseCachingDisabled: global.responseCachingDisabled)
        let result = try await admission.preview(input, policy: policy)
        try validate(input.context)
        guard previewRequest == input.context.operation else {
            throw composedCatalogFailure(.staleGeneration, input.context)
        }
        preview = result.candidate.validation.isAdmissible ? result : nil
        return result.candidate
    }

    func add(_ candidate: SourceCandidate, consent: SourceConsent) async throws -> SourceID {
        try validate(candidate.context)
        guard let preview, preview.candidate == candidate else {
            throw composedCatalogFailure(.staleGeneration, candidate.context)
        }
        self.preview = nil
        let result = try await admission.add(preview, consent: consent, batchID: UUID())
        if case .unknown(let failure) = result.receipt.disposition { throw failure }
        guard let admitted = result.admittedSourceID else { throw composedCatalogFailure(.integrityFailure, candidate.context) }
        return admitted
    }

    func refresh(_ id: SourceID, policy: FetchPolicy) async throws -> CatalogRevision {
        try validate(policy.context)
        let baseline = try await repository.refreshBaseline(policy)
        guard baseline.source.id == id else { throw composedCatalogFailure(.staleGeneration, policy.context) }
        let global = try await globalConfiguration()
        let config = try await resolved(baseline.source, request: policy.context, global: global)
        let selected = try SourceRefreshRequest(policy: policy, configuration: config)
        guard let result = try await refreshes.refresh([selected]).first else {
            throw composedCatalogFailure(.integrityFailure, policy.context)
        }
        switch result.outcome {
        case .updated(let revision), .unchanged(let revision): return revision
        case .failed(let failure, _): throw failure
        }
    }

    func releases(_ query: ReleaseQuery) async throws -> [ReleaseDescriptor] {
        try validate(query.context)
        return try await repository.releases(query)
    }

    func select(_ release: ReleaseID, target: TargetCompatibility) async throws -> AcquisitionSpec {
        try validate(target.context)
        let expected = try await repository.revision(deadline: target.context.deadline)
        try validate(target.context)
        let selected = try await repository.select(release, target: target, expected: expected, batchID: UUID())
        try validate(target.context)
        ingressSelection = selected
        return selected
    }

    func takeIngress(_ spec: AcquisitionSpec) async throws -> FrozenCatalogIngress {
        guard ingressSelection == spec, !Task.isCancelled, !spec.deadline.isExpired(at: clock.now()) else {
            throw composedCatalogFailure(.staleGeneration)
        }
        ingressSelection = nil
        guard let release = try await repository.historicalSelection(operation: spec.operation, deadline: spec.deadline),
              spec.releaseID == release.id, spec.scope.appID == .catalog(release.key.sourceApplication),
              spec.source == .remote(release.artifactURL), spec.expectedDigest == release.contentDigest,
              spec.expectedByteCount == release.expectedByteCount else {
            throw composedCatalogFailure(.integrityFailure)
        }
        return FrozenCatalogIngress(spec: spec, release: release)
    }

    nonisolated func remove(_ id: SourceID, expectedRevision: UInt64) async throws -> SourceRemovalReceipt {
        // The production route carries the exact owner's decision request and its answer.
        throw composedCatalogFailure(.userRejected)
    }

    func prepareRemoval(_ request: CatalogRequestContext, revision: UInt64) async throws -> CatalogRemovalAdmission {
        try validate(request)
        let removal = self.removal
        let plan = try await removal.prepare(request, expectedSourceRevision: revision)
        try validate(request)
        return CatalogRemovalAdmission(decision: plan.decision) { answer in
            switch try await removal.remove(plan, answer: answer) {
            case .removed(let receipt, _): return receipt
            case .reconciliationRequired(let failure, _): throw failure
            case .cacheRetirementPending(_, _, _, _, let failure): throw failure
            }
        }
    }

    func read(_ request: CatalogBrowseRequest) async throws -> CatalogBrowseSnapshot {
        guard request.context == context else { throw composedCatalogFailure(.staleGeneration) }
        let scope = try context.request(operation: request.operation, deadline: request.deadline)
        try validate(scope)
        let global = try await globalConfiguration()
        let baseline = try await repository.sourceAdmissionSnapshot(context: scope)
        var sources: [CatalogBrowseSource] = []
        var searchInputs: [SearchCategoryAndSorting.Source] = []
        var featuredInputs: [FeaturedAndRecentlyUpdated.Source] = []
        for entry in baseline.registry.entries {
            try validate(scope)
            guard let source = try await repository.source(entry.sourceID, deadline: scope.deadline),
                  source.requested == entry.identities.current, source.finalIdentity == entry.finalIdentity else {
                throw composedCatalogFailure(.integrityFailure, scope)
            }
            guard !source.tombstoned else { continue }
            let sourceScope = try scoped(source, from: scope)
            let observed = try observation(source, request: sourceScope)
            let config = try await resolved(source, request: sourceScope, global: global)
            let name = try source.metadata?.name ?? CatalogText(CatalogPresentationModel.displayOrigin(source.finalIdentity) ?? "Source")
            sources.append(.init(name: name, trust: source.trust, observation: observed,
                                 responseCachingDisabled: config.responseCachingDisabled, sourceRevision: source.revision))
            guard source.trust != .blocked, let revision = source.lastGood else { continue }
            let detail = try await repository.sourceDetails(sourceScope)
            guard detail.source == source else { throw composedCatalogFailure(.staleGeneration, sourceScope) }
            let recent = try await compatibleReleases(detail.applications, revision: revision, scope: sourceScope, configuration: config)
            let entries = detail.applications.enumerated().map { index, app in
                SearchCategoryAndSorting.Entry(application: app, feedOrder: UInt32(index), latestSupportedRelease: recent[app.key])
            }
            searchInputs.append(.init(context: sourceScope, observation: observed, trust: source.trust, entries: entries))
            featuredInputs.append(try .init(record: source, context: sourceScope, applications: detail.applications,
                                            latestSupported: recent, installed: try await installedKeys?(source.id, sourceScope) ?? []))
        }

        let category = request.criteria.category.flatMap { SearchCategoryAndSorting.Category(rawValue: $0.value) }
        guard request.criteria.category == nil || category != nil else { throw composedCatalogFailure(.invalidInput, scope) }
        let search = try SearchCategoryAndSorting.query(sources: searchInputs, context: scope, configuration: global,
            operatingSystem: context.operatingSystem, platform: context.platform, searchText: request.criteria.search?.value ?? "",
            sourceID: request.criteria.source, category: category, sorting: request.criteria.sort.ownerSorting,
            locale: .current, clock: clock)
        let highlighted = try FeaturedAndRecentlyUpdated.project(featuredInputs, context: scope,
            operatingSystem: context.operatingSystem, platform: context.platform, locale: .current, clock: clock)
        let applications = search.entries.map(\.application)
        let visible = Set(applications.map(\.key))
        let categories = try search.availableCategories.map { category in
            CatalogCategory(id: try CatalogText(category.rawValue), name: try CatalogText(category.rawValue.capitalized))
        }
        guard try await repository.revision(deadline: scope.deadline) == baseline.revision,
              try await globalConfiguration() == global else { throw composedCatalogFailure(.staleGeneration, scope) }
        try validate(scope)
        return try CatalogBrowseSnapshot(request: request, sources: sources, categories: categories, applications: applications,
            featured: highlighted.featured.flatMap(\.applications).filter(visible.contains),
            recentlyUpdated: highlighted.recentlyUpdated.filter(visible.contains))
    }

    nonisolated func media(openWebsite: @escaping @MainActor @Sendable (URL) async throws -> Bool) -> AppMediaAccess {
        AppMediaAccess(read: { try await self.readMedia($0) },
            readImage: { throw composedCatalogFailure(.unavailable, $0.media.context) },
            handoff: nil, openWebsite: openWebsite)
    }

    private func readMedia(_ request: AppMediaReadRequest) async throws -> AppMediaReadResult {
        let presented = request.presentation
        let scope = request.context
        try validate(scope)
        guard context == presented.context, scope.scope.appID == .catalog(presented.application.key) else {
            throw composedCatalogFailure(.staleGeneration, scope)
        }
        let baseline = try await repository.revision(deadline: scope.deadline)
        let app = try await repository.application(presented.application.key, context: scope)
        let sourceScope = try context.request(source: presented.application.revision, operation: scope.operation, deadline: scope.deadline)
        guard app == presented.application,
              let source = try await repository.source(presented.application.key.sourceID, deadline: scope.deadline),
              source.lastGood == presented.application.revision, source.trust == presented.trust else {
            throw composedCatalogFailure(.staleGeneration, scope)
        }
        let feed = try await news(sourceScope)
        let supplements = presented.application.news.map { item in
            let entry = feed.entries.first { $0.item == item }
            return AppMediaNewsSupplement(item: item, image: entry?.artwork, linkedApplication: nil, action: nil)
        }
        let revision = presented.application.revision
        let query = try ReleaseQuery(sourceApplication: presented.application.key,
            targetOS: context.operatingSystem, platform: context.platform, catalogRevision: revision, context: scope)
        let releases = try await repository.releaseHistory(query)
        let roster = Set(releases)
        guard presented.releases.allSatisfy(roster.contains),
              try await repository.revision(deadline: scope.deadline) == baseline else {
            throw composedCatalogFailure(.staleGeneration, scope)
        }
        try validate(scope)
        return AppMediaReadResult(request: request,
            notes: presented.releases.compactMap { release in release.notes.map { .init(release: release, text: $0) } },
            news: supplements, freshness: presented.isCurrent && source.lastFailure == nil ? .current : .retained)
    }

    func news(_ request: CatalogRequestContext) async throws -> NewsAndLinkedInstallation {
        try validate(request)
        return try await NewsAndLinkedInstallation.load(request, clock: clock,
            readRegistry: { try await self.repository.sourceAdmissionSnapshot(context: $0) },
            readSource: { try await self.repository.newsSource($0, context: $1) })
    }

    func article(_ entry: NewsAndLinkedInstallation.Entry, from news: NewsAndLinkedInstallation,
                 request: CatalogRequestContext) async throws -> NewsAndLinkedInstallation.ArticleDestination? {
        try validate(request)
        return try await news.articleDestination(for: entry.key, operatingSystem: context.operatingSystem,
            platform: context.platform, context: request, clock: clock,
            readSource: { try await self.repository.newsSource($0, context: $1) })
    }

    func linkedApplication(_ entry: NewsAndLinkedInstallation.Entry, from news: NewsAndLinkedInstallation,
                           request: CatalogRequestContext) async throws -> ReleaseQuery? {
        try validate(request)
        return try await news.applicationDestination(for: entry.key, operatingSystem: context.operatingSystem,
            platform: context.platform, context: request, clock: clock,
            readSource: { try await self.repository.newsSource($0, context: $1) })
    }

    private func compatibleReleases(_ applications: [SourceApplication], revision: CatalogRevision,
                                    scope: CatalogRequestContext, configuration: M09ResolvedSourceConfiguration) async throws
        -> [SourceApplicationKey: ReleaseDescriptor] {
        var releases: [SourceApplicationKey: ReleaseDescriptor] = [:]
        for app in applications {
            try validate(scope)
            let scoped = try context.request(source: revision, application: app.key, operation: scope.operation, deadline: scope.deadline)
            let query = try ReleaseQuery(sourceApplication: app.key, targetOS: context.operatingSystem, platform: context.platform,
                                         catalogRevision: revision, context: scoped)
            let versions = try await VersionsAndReleaseNotes.load(query, application: app, configuration: configuration,
                clock: clock, readHistory: { try await self.repository.releaseHistory($0) })
            releases[app.key] = versions.configuredBetaTrack?.latestCompatible ?? versions.stableTrack?.latestCompatible
        }
        return releases
    }

    private func observation(_ source: CatalogSourceRecord, request: CatalogRequestContext) throws -> CatalogObservation {
        let failure = source.lastFailure.map { Failure(classification: $0, operationID: request.operation.operationID,
            attemptID: request.operation.attemptID, scope: request.scope) }
        let freshness: CatalogFreshness = source.lastGood == nil ? .unavailable : failure == nil ? .current : .stale
        return try CatalogObservation(sourceID: source.id, lastGoodRevision: source.lastGood, freshness: freshness,
            lastFailure: freshness == .unavailable ? failure ?? composedCatalogFailure(.unavailable, request) : failure)
    }

    private func globalConfiguration() async throws -> M09GlobalConfiguration {
        try await M09Settings.loadGlobalConfiguration(from: configuration, expectedScope: SettingScope(identity: context.scope),
                                                      expectedRevision: context.configuration.revision)
    }

    private func resolved(_ record: CatalogSourceRecord, request: CatalogRequestContext, global: M09GlobalConfiguration) async throws
        -> M09ResolvedSourceConfiguration {
        let override = try await sourceConfiguration(record, request)
        guard override.scope.identity == request.scope else { throw composedCatalogFailure(.staleGeneration, request) }
        try validate(request)
        return try M09ResolvedSourceConfiguration(global: global, source: override)
    }

    private func scoped(_ source: CatalogSourceRecord, from request: CatalogRequestContext) throws -> CatalogRequestContext {
        let exact = try Scope(installationID: request.scope.installationID, sourceID: source.id)
        return CatalogRequestContext(operation: request.operation, scope: exact, generations: request.generations,
                                     sourceGeneration: source.generation, deadline: request.deadline)
    }

    private func validate(_ request: CatalogRequestContext) throws {
        guard request.scope.installationID == context.scope.installationID, request.scope.accountID == nil,
              request.scope.deviceID == nil, request.scope.teamID == nil,
              request.scope.sourceID != nil || request.sourceGeneration == context.registryGeneration else {
            throw composedCatalogFailure(.staleGeneration, request)
        }
        try request.validate(currentScope: request.scope, currentGenerations: context.generations,
                             currentSourceGeneration: request.sourceGeneration, at: clock.now())
    }

    nonisolated static func deadline(_ clock: any MonotonicClock) throws -> MonotonicDeadline {
        let now = clock.now().uptimeNanoseconds
        let (end, overflow) = now.addingReportingOverflow(30_000_000_000)
        guard !overflow else { throw composedCatalogFailure(.deadlineExceeded) }
        return .init(instant: .init(uptimeNanoseconds: end))
    }
}

private extension CatalogSort {
    var ownerSorting: M09AppSorting? {
        switch self {
        case .feed: nil
        case .name: .name
        case .developer: .developer
        case .recentlyUpdated: .lastUpdated
        }
    }
}

func composedCatalogFailure(_ code: FailureCode, _ request: CatalogRequestContext? = nil) -> Failure {
    let cancelled = code == .cancelled || code == .deadlineExceeded
    return Failure(classification: .init(domain: cancelled ? .cancellation : .application, code: code, phase: .validating,
        retry: .newAttempt, effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .startNewAttempt),
        operationID: request?.operation.operationID, attemptID: request?.operation.attemptID, scope: request?.scope)
}

#if os(iOS)
import SwiftUI
import UIKit

struct CatalogRouteView: View {
    let load: @Sendable () async throws -> CatalogComposition
    var loadIngress: (@Sendable () async throws -> ArtifactIngressComposition)? = nil
    let decide: CatalogDecisionRequest
    let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    @State private var owner: CatalogComposition?
    @State private var issue: CatalogScreenIssue?
    @State private var artifact: ArtifactIngressEntry?
    @State private var choosingIPA = false
    @State private var documentScene: IdentityDecisionScene?
    @State private var ingressTask: Task<Void, Never>?

    var body: some View {
        Group {
            if let owner {
                CatalogView(context: owner.context, access: owner.access, decide: decide,
                    media: owner.media { await UIApplication.shared.open($0) }, newsOwner: owner,
                    selectedRelease: { selected in beginCatalogIngress(selected, owner: owner) }, scene: scene)
            } else if let issue {
                Text(issue.message)
            } else {
                ProgressView("Opening catalog")
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if owner != nil, loadIngress != nil {
                    Menu {
                        Button("Choose IPA File") {
                            guard artifact == nil, ingressTask == nil, let expected = scene() else { return }
                            documentScene = expected
                            choosingIPA = true
                        }
                        Button("Enter Download URL") {
                            guard artifact == nil, ingressTask == nil, let expected = scene() else { return }
                            artifact = ArtifactIngressEntry(input: nil, scene: expected)
                        }
                    } label: { Label("Import App", systemImage: "plus") }
                }
            }
        }
        .fileImporter(isPresented: $choosingIPA, allowedContentTypes: [ArtifactIngressEntry.ipa]) { result in
            let expected = documentScene
            documentScene = nil
            guard let expected, scene() == expected, artifact == nil, ingressTask == nil else { return }
            if case .success(let url) = result { artifact = ArtifactIngressEntry(input: .document(url), scene: expected) }
        }
        .sheet(item: $artifact) { selected in
            if let loadIngress { ArtifactIngressSheet(entry: selected, load: loadIngress, scene: scene) }
        }
        .onDisappear { ingressTask?.cancel() }
        .task(id: scene()) {
            guard owner == nil, let expected = scene() else { return }
            issue = nil
            do {
                let ready = try await load()
                guard !Task.isCancelled, scene() == expected else { return }
                owner = ready
            } catch {
                guard !Task.isCancelled, scene() == expected else { return }
                issue = CatalogScreenIssue(error)
            }
        }
    }
    private func beginCatalogIngress(_ selected: AcquisitionSpec, owner: CatalogComposition) {
        guard loadIngress != nil, artifact == nil, ingressTask == nil, let expected = scene() else { return }
        ingressTask = Task { @MainActor in
            defer { ingressTask = nil }
            do {
                let exact = try await owner.takeIngress(selected)
                guard !Task.isCancelled, scene() == expected, artifact == nil else { return }
                artifact = ArtifactIngressEntry(input: .catalog(exact), scene: expected)
            } catch {
                guard !Task.isCancelled, scene() == expected, artifact == nil else { return }
                issue = CatalogScreenIssue(error)
            }
        }
    }

}

struct CatalogNewsView: View {
    let owner: CatalogComposition
    let decide: CatalogDecisionRequest?
    let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    let openApplication: @MainActor (ReleaseQuery) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var news: NewsAndLinkedInstallation?
    @State private var issue: CatalogScreenIssue?
    @State private var busy = false
    @State private var task: Task<Void, Never>?
    @State private var decisionValidity: IdentityDecisionValidity?

    var body: some View {
        NavigationView {
            List {
                if let issue { Text(issue.message) }
                if let news {
                    if news.entries.isEmpty { Text("No news from your sources.") }
                    ForEach(news.entries, id: \.key) { entry in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(verbatim: entry.item.title.value).font(.headline)
                            Text(verbatim: entry.item.body.value)
                            if entry.freshness != .current {
                                Text("Previously saved").font(.footnote).foregroundColor(.secondary)
                            }
                            if entry.linkedApplication != nil {
                                Button("View app") { begin(entry, feed: news, linked: true) }
                                    .disabled(busy)
                            }
                            if entry.item.link != nil {
                                Button("Open article") { begin(entry, feed: news, linked: false) }
                                    .disabled(busy || decide == nil)
                            }
                        }
                    }
                } else if issue == nil {
                    ProgressView("Loading news")
                }
            }
            .navigationTitle("News")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .accessibilityIdentifier("catalog-news-feed")
        }
        .task(id: scene()) {
            guard let expected = scene() else { return }
            do {
                let result = try await owner.news(request())
                guard !Task.isCancelled, scene() == expected else { return }
                news = result
            } catch {
                guard !Task.isCancelled, scene() == expected else { return }
                issue = CatalogScreenIssue(error)
            }
        }
        .onDisappear {
            decisionValidity?.invalidate()
            task?.cancel()
        }
    }

    private func request(for entry: NewsAndLinkedInstallation.Entry? = nil) throws -> CatalogRequestContext {
        try owner.context.request(source: entry?.revision,
            operation: .init(operationID: .init(UUID()), attemptID: .init(UUID())),
            deadline: CatalogComposition.deadline(owner.clock))
    }

    private func begin(_ entry: NewsAndLinkedInstallation.Entry, feed: NewsAndLinkedInstallation, linked: Bool) {
        guard !busy, let expected = scene() else { return }
        busy = true
        issue = nil
        task = Task { @MainActor in
            defer {
                busy = false
                decisionValidity = nil
            }
            do {
                let exact = try request(for: entry)
                if linked {
                    guard let query = try await owner.linkedApplication(entry, from: feed, request: exact),
                          !Task.isCancelled, scene() == expected, await openApplication(query) else {
                        throw CatalogScreenIssue.stale
                    }
                    guard !Task.isCancelled, scene() == expected else { return }
                    dismiss()
                } else {
                    try await openArticle(entry, feed: feed, request: exact, expected: expected)
                }
            } catch {
                guard !Task.isCancelled, scene() == expected else { return }
                issue = CatalogScreenIssue(error)
            }
        }
    }

    private func openArticle(_ entry: NewsAndLinkedInstallation.Entry, feed: NewsAndLinkedInstallation,
                             request: CatalogRequestContext, expected: IdentityDecisionScene) async throws {
        guard let decide, case .website(let destination) = try await owner.article(entry, from: feed, request: request),
              !Task.isCancelled, scene() == expected else { throw CatalogScreenIssue.stale }
        let confirmation = try DecisionRequest(id: .init(UUID()), operationID: request.operation.operationID,
            attemptID: request.operation.attemptID, generations: request.generations, deadline: request.deadline,
            choices: [.approve, .reject])
        let validity = IdentityDecisionValidity()
        decisionValidity = validity
        let answer = try await decide(confirmation, .visitExternal(origin: destination.origin), expected, validity)
        guard !Task.isCancelled, scene() == expected, validity.isCurrent else { throw CatalogScreenIssue.cancelled }
        guard try confirmation.validate(answer, in: .init(operationID: confirmation.operationID,
            attemptID: confirmation.attemptID, generations: confirmation.generations), at: owner.clock.now()) == .approve else {
            throw CatalogScreenIssue.refused
        }
        guard try await owner.article(entry, from: feed, request: request) == .website(destination),
              !Task.isCancelled, scene() == expected, validity.isCurrent else { throw CatalogScreenIssue.stale }
        openURL(destination.url)
    }
}
#endif
