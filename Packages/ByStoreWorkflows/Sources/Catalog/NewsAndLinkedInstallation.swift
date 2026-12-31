@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// A bounded M09 news observation. The article and its banner are separately selected.
@_spi(PrivateStore)
public struct NewsAndLinkedInstallation: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public typealias ReadRegistry = @Sendable (CatalogRequestContext) async throws
        -> (revision: StoreRevision, registry: CatalogRegistryRecord)
    public typealias ReadSource = @Sendable (SourceID, CatalogRequestContext) async throws
        -> (source: CatalogSourceRecord, legacyApplications: [SourceApplication])?
    public typealias ReadLinkedOffer = @Sendable (CatalogAppMetadata) async throws -> LinkedOffer?

    public struct Key: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let sourceID: SourceID
        public let identifier: CatalogText

        public init(sourceID: SourceID, identifier: CatalogText) {
            self.sourceID = sourceID
            self.identifier = identifier
        }

        public var description: String { "NewsAndLinkedInstallation.Key(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Entry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let key: Key
        public let revision: CatalogRevision
        public let item: CatalogNewsItem
        public let artwork: CatalogArtwork?
        public let linkedApplication: SourceApplicationKey?
        public let isSilent: Bool
        public let freshness: CatalogFreshness
        fileprivate let sourceRevision: UInt64
        fileprivate let feedIndex: Int

        public var caption: AttributedString { AttributedString(item.body.value) }
        public var description: String { "NewsAndLinkedInstallation.Entry(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum ArticleDestination: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case website(SourceDetailAndExternalLinks.WebsiteDestination)
        case application(ReleaseQuery)

        public var description: String { "NewsAndLinkedInstallation.ArticleDestination(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// M11 supplies the current offer. M09 checks catalog membership and hands off exact inputs.
    public enum LinkedOffer: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case install(ReleaseDescriptor, AppInstalledStateSnapshot)
        case update(ReleaseDescriptor, AppInstalledStateSnapshot)
        case open(AppInstalledStateSnapshot)

        public var description: String { "NewsAndLinkedInstallation.LinkedOffer(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct LinkedSelection: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let article: Key
        public let application: CatalogAppMetadata
        public let offer: LinkedOffer

        public var description: String { "NewsAndLinkedInstallation.LinkedSelection(<redacted>)" }
        public var debugDescription: String { description }
    }

    public let context: CatalogRequestContext
    public let entries: [Entry]

    private init(context: CatalogRequestContext, entries: [Entry]) {
        self.context = context
        self.entries = entries
    }

    public static func load(_ context: CatalogRequestContext, limit: Int = SourceApplication.maximumNewsItems,
                            clock: any MonotonicClock, readRegistry: ReadRegistry, readSource: ReadSource) async throws -> Self {
        try check(context, clock)
        guard context.scope.appID == nil, (1...SourceApplication.maximumNewsItems).contains(limit) else {
            throw failure(.invalidInput, context)
        }
        if let sourceID = context.scope.sourceID {
            guard let (source, legacy) = try await observedSource(sourceID, context, clock, readSource),
                  !source.tombstoned, source.trust != .blocked else { throw failure(.unavailable, context) }
            return Self(context: context, entries: Array(try entries(in: source, legacy: legacy, context: context, clock: clock)
                .sorted(by: precedes).prefix(limit)))
        }
        do {
            let baseline = try await readRegistry(context)
            try check(context, clock)
            let scope = try Scope(installationID: context.scope.installationID)
            guard baseline.registry.installationID == scope.installationID,
                  baseline.revision.scope == scope, baseline.revision.generations == .init() else {
                throw failure(.staleGeneration, context)
            }
            var displayed: [Entry] = []
            for entry in baseline.registry.entries {
                guard let (source, legacy) = try await observedSource(entry.sourceID, context, clock, readSource),
                      source.requested == entry.identities.current, source.finalIdentity == entry.finalIdentity else {
                    throw failure(.integrityFailure, context)
                }
                let items = try entries(in: source, legacy: legacy, context: context, clock: clock)
                displayed = Array((displayed + items).sorted(by: precedes).prefix(limit))
            }
            let current = try await readRegistry(context)
            try check(context, clock)
            guard current.revision == baseline.revision, current.registry == baseline.registry else {
                throw failure(.staleGeneration, context)
            }
            return Self(context: context, entries: displayed)
        } catch {
            try check(context, clock)
            throw readFailure(error, context)
        }
    }

    public func articleDestination(for key: Key, operatingSystem: CatalogOSVersion, platform: ReleasePlatformID,
                                   context action: CatalogRequestContext, clock: any MonotonicClock,
                                   readSource: ReadSource) async throws -> ArticleDestination? {
        let entry = try await currentEntry(key, context: action, clock: clock, readSource: readSource)
        if let url = entry.item.link {
            return .website(try SourceDetailAndExternalLinks.browserDestination(url, presentation: .inApp, context: action))
        }
        return try Self.linkedQuery(entry, operatingSystem: operatingSystem, platform: platform, context: action)
            .map(ArticleDestination.application)
    }

    /// Navigating to catalog details needs current source membership. An installation or
    /// launch still requires a separate app-owner offer and operation.
    public func applicationDestination(for key: Key, operatingSystem: CatalogOSVersion, platform: ReleasePlatformID,
                                       context action: CatalogRequestContext, clock: any MonotonicClock,
                                       readSource: ReadSource) async throws -> ReleaseQuery? {
        let entry = try await currentEntry(key, context: action, clock: clock, readSource: readSource)
        return try Self.linkedQuery(entry, operatingSystem: operatingSystem, platform: platform, context: action)
    }

    /// The banner must use current app metadata and an exact owner offer even when the article has a website.
    public func linkedSelection(for key: Key, operatingSystem: CatalogOSVersion, platform: ReleasePlatformID,
                                context action: CatalogRequestContext, clock: any MonotonicClock, readSource: ReadSource,
                                readApplication: CatalogAppMetadata.ReadApplication, readReleases: CatalogAppMetadata.ReadReleases,
                                readOffer: ReadLinkedOffer) async throws -> LinkedSelection? {
        let entry = try await currentEntry(key, context: action, clock: clock, readSource: readSource)
        guard entry.freshness == .current,
              let query = try Self.linkedQuery(entry, operatingSystem: operatingSystem, platform: platform, context: action),
              let application = try await CatalogAppMetadata.load(query, clock: clock,
                  readApplication: readApplication, readReleases: readReleases) else { return nil }
        try Self.check(action, clock)
        let offer: LinkedOffer?
        do {
            offer = try await readOffer(application)
        } catch {
            try Self.check(action, clock)
            throw Self.readFailure(error, action)
        }
        _ = try await currentEntry(key, context: action, clock: clock, readSource: readSource)
        guard let offer else { return nil }
        try Self.validate(offer, application: application)
        return LinkedSelection(article: key, application: application, offer: offer)
    }

    /// With a confirmed before and after corpus, give M12 only new, explicitly nonsilent stories.
    public static func notificationCandidates(previous: CatalogSourceRecord, current: CatalogSourceRecord,
                                             context: CatalogRequestContext, clock: any MonotonicClock) throws -> [Entry] {
        try check(context, clock)
        guard context.scope.appID == nil, context.scope.sourceID == current.id,
              previous.id == current.id, current.installationID == context.scope.installationID,
              previous.installationID == current.installationID, previous.generation == current.generation,
              current.generation == context.sourceGeneration else { throw failure(.staleGeneration, context) }
        guard current.lastFailure == nil, let before = previous.lastGood, let after = current.lastGood,
              after.revision > before.revision, let priorItems = previous.news, current.news != nil else { return [] }
        let seen = Set(priorItems.map(\.item.identifier))
        return try entries(in: current, legacy: [], context: context, clock: clock)
            .filter { !$0.isSilent && !seen.contains($0.key.identifier) }.sorted(by: precedes)
    }

    private func currentEntry(_ key: Key, context action: CatalogRequestContext, clock: any MonotonicClock,
                              readSource: ReadSource) async throws -> Entry {
        try Self.check(action, clock)
        guard let displayed = entries.first(where: { $0.key == key }) else { throw Self.failure(.unavailable, action) }
        let scope = try Scope(installationID: context.scope.installationID, accountID: context.scope.accountID,
            teamID: context.scope.teamID, deviceID: context.scope.deviceID, sourceID: key.sourceID)
        try action.validate(currentScope: scope, currentGenerations: context.generations,
                            currentSourceGeneration: displayed.revision.sourceGeneration, at: clock.now())
        guard let (source, legacy) = try await Self.observedSource(key.sourceID, action, clock, readSource),
              try Self.entries(in: source, legacy: legacy, context: action, clock: clock).contains(displayed) else {
            throw Self.failure(.staleGeneration, action)
        }
        return displayed
    }

    private static func linkedQuery(_ entry: Entry, operatingSystem: CatalogOSVersion, platform: ReleasePlatformID,
                                    context: CatalogRequestContext) throws -> ReleaseQuery? {
        guard let key = entry.linkedApplication else { return nil }
        let scope = try Scope(installationID: context.scope.installationID, accountID: context.scope.accountID,
            teamID: context.scope.teamID, deviceID: context.scope.deviceID, appID: .catalog(key), sourceID: key.sourceID)
        let exact = CatalogRequestContext(operation: context.operation, scope: scope, generations: context.generations,
            sourceGeneration: context.sourceGeneration, deadline: context.deadline)
        return try ReleaseQuery(sourceApplication: key, targetOS: operatingSystem, platform: platform,
                                catalogRevision: entry.revision, context: exact)
    }

    private static func validate(_ offer: LinkedOffer, application: CatalogAppMetadata) throws {
        let context = application.query.context
        let expected = application.application.key
        let state: AppInstalledStateSnapshot
        switch offer {
        case .install(let release, let observed):
            guard observed.presence == .absent, application.compatibleReleases.contains(release) else {
                throw failure(.unavailable, context)
            }
            state = observed
        case .update(let release, let observed):
            guard observed.presence == .present, application.compatibleReleases.contains(release) else {
                throw failure(.unavailable, context)
            }
            state = observed
        case .open(let observed):
            guard observed.presence == .present, observed.currentRecord?.activity == .active else {
                throw failure(.unavailable, context)
            }
            state = observed
        }
        let scope = context.scope
        let target: ApplicationScopeID = state.presence == .absent ? .catalog(expected) : .installed(state.key)
        guard state.operationID == context.operation.operationID, state.generations == context.generations,
              state.scope.appID == target, sameAuthority(state.scope, scope),
              [state.currentRecord, state.lastKnownGoodRecord].compactMap({ $0 }).allSatisfy({
                  sameAuthority($0.scope, scope) && $0.originalMainBundleID == expected.originalBundleID
              }) else { throw failure(.staleGeneration, context) }
    }

    private static func sameAuthority(_ candidate: Scope, _ current: Scope) -> Bool {
        candidate.installationID == current.installationID && candidate.accountID == current.accountID
            && candidate.teamID == current.teamID && candidate.deviceID == current.deviceID
            && candidate.sourceID == current.sourceID
    }

    private static func observedSource(_ id: SourceID, _ context: CatalogRequestContext, _ clock: any MonotonicClock,
                                       _ read: ReadSource) async throws -> (CatalogSourceRecord, [SourceApplication])? {
        try check(context, clock)
        do {
            let result = try await read(id, context)
            try check(context, clock)
            guard let result else { return nil }
            guard result.source.id == id, result.source.installationID == context.scope.installationID,
                  context.scope.sourceID == nil || result.source.generation == context.sourceGeneration else {
                throw failure(.staleGeneration, context)
            }
            return (result.source, result.legacyApplications)
        } catch {
            try check(context, clock)
            throw readFailure(error, context)
        }
    }

    private static func entries(in source: CatalogSourceRecord, legacy: [SourceApplication],
                                context: CatalogRequestContext, clock: any MonotonicClock) throws -> [Entry] {
        guard !source.tombstoned, source.trust != .blocked, let revision = source.lastGood else { return [] }
        let stories: [CatalogSourceNews]
        if let news = source.news {
            stories = news
        } else {
            guard legacy.count == source.applications.count, legacy.map(\.key) == source.applications,
                  legacy.allSatisfy({ $0.revision == revision }) else { throw failure(.integrityFailure, context) }
            var retained: [CatalogSourceNews] = []
            for app in legacy {
                guard app.news.count <= SourceApplication.maximumNewsItems - retained.count else {
                    throw failure(.integrityFailure, context)
                }
                retained += try app.news.map {
                    try CatalogSourceNews(item: $0, appBundleID: app.key.originalBundleID, artwork: nil, requestsNotification: false)
                }
            }
            guard Set(retained.map(\.item.identifier)).count == retained.count else {
                throw failure(.integrityFailure, context)
            }
            stories = retained
        }
        let applications = Set(source.applications)
        return try stories.enumerated().map { index, story in
            try check(context, clock)
            let linked = story.appBundleID.map { SourceApplicationKey(sourceID: source.id, originalBundleID: $0) }
                .flatMap { applications.contains($0) ? $0 : nil }
            return Entry(key: Key(sourceID: source.id, identifier: story.item.identifier),
                revision: revision, item: story.item, artwork: story.artwork, linkedApplication: linked,
                isSilent: !story.requestsNotification, freshness: source.lastFailure == nil ? .current : .stale,
                sourceRevision: source.revision, feedIndex: index)
        }
    }

    private static func precedes(_ lhs: Entry, _ rhs: Entry) -> Bool {
        switch (lhs.item.publishedAt, rhs.item.publishedAt) {
        case let (left?, right?) where left != right: return left > right
        case (.some, nil): return true
        case (nil, .some): return false
        default: break
        }
        if lhs.feedIndex != rhs.feedIndex { return lhs.feedIndex < rhs.feedIndex }
        return lhs.key.sourceID.rawValue.uuidString < rhs.key.sourceID.rawValue.uuidString
    }

    private static func check(_ context: CatalogRequestContext, _ clock: any MonotonicClock) throws {
        try context.validate(currentScope: context.scope, currentGenerations: context.generations,
                             currentSourceGeneration: context.sourceGeneration, at: clock.now())
    }

    private static func failure(_ code: FailureCode, _ context: CatalogRequestContext) -> Failure {
        Failure(classification: .init(domain: .application, code: code, phase: .validating, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, scope: context.scope)
    }

    private static func readFailure(_ error: any Error, _ context: CatalogRequestContext) -> Failure {
        Failure.normalized(error, as: .init(domain: .persistence, code: .persistenceFailure,
            phase: .validating, retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }

    public var description: String { "NewsAndLinkedInstallation(<redacted>)" }
    public var debugDescription: String { description }
}
