@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// Immutable Featured, New & Updated and category collections over admitted catalog records.
@_spi(PrivateStore)
public struct FeaturedAndRecentlyUpdated: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public struct Source: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        fileprivate let catalog: SearchCategoryAndSorting.Source
        fileprivate let featured: [OriginalBundleID]?
        fileprivate let installed: Set<SourceApplicationKey>

        /// Installed keys come from the installed-app owner. The catalog defines app membership,
        /// feed order and the latest supported release supplied for display.
        public init(record: CatalogSourceRecord, context: CatalogRequestContext, applications: [SourceApplication],
                    latestSupported: [SourceApplicationKey: ReleaseDescriptor],
                    installed: Set<SourceApplicationKey>) throws {
            guard record.installationID == context.scope.installationID, record.id == context.scope.sourceID,
                  record.generation == context.sourceGeneration, context.scope.appID == nil,
                  installed.allSatisfy({ $0.sourceID == record.id }) else {
                throw FeaturedAndRecentlyUpdated.failure(.staleGeneration, context)
            }
            let order = Dictionary(uniqueKeysWithValues: record.applications.enumerated().map {
                ($0.element, UInt32($0.offset))
            })
            let releaseKeys = Set(record.releases)
            let appKeys = Set(applications.map(\.key))
            guard appKeys.count == applications.count, Set(latestSupported.keys).isSubset(of: appKeys) else {
                throw FeaturedAndRecentlyUpdated.failure(.integrityFailure, context)
            }
            let entries = try applications.map { application -> SearchCategoryAndSorting.Entry in
                let release = latestSupported[application.key]
                guard let feedOrder = order[application.key], application.revision == record.lastGood,
                      release.map({ releaseKeys.contains($0.key) }) ?? true else {
                    throw FeaturedAndRecentlyUpdated.failure(.staleGeneration, context)
                }
                return .init(application: application, feedOrder: feedOrder, latestSupportedRelease: release)
            }
            let lastGood = record.tombstoned ? nil : record.lastGood
            let lastFailure = record.lastFailure.map { Failure(classification: $0,
                operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope) }
            let freshness: CatalogFreshness
            let observedFailure: Failure?
            if lastGood == nil {
                freshness = .unavailable
                observedFailure = lastFailure ?? FeaturedAndRecentlyUpdated.failure(.unavailable, context)
            } else {
                freshness = lastFailure == nil ? .current : .stale
                observedFailure = lastFailure
            }
            let observation = try CatalogObservation(sourceID: record.id, lastGoodRevision: lastGood,
                freshness: freshness, lastFailure: observedFailure)
            catalog = .init(context: context, observation: observation, trust: record.trust, entries: entries)
            featured = record.featuredApps
            self.installed = installed
        }

        public var description: String { "FeaturedAndRecentlyUpdated.Source(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Section: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let sourceID: SourceID
        public let applications: [SourceApplicationKey]
        /// Preserves the distinction between absent and explicitly empty publisher ordering.
        public let publisherSelection: [SourceApplicationKey]?
        fileprivate let hasUninstalledApps: Bool

        public var description: String { "FeaturedAndRecentlyUpdated.Section(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct CategoryItem: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let category: SearchCategoryAndSorting.Category
        public let representative: SourceApplicationKey

        public var description: String { "FeaturedAndRecentlyUpdated.CategoryItem(<redacted>)" }
        public var debugDescription: String { description }
    }

    public static let recentLimit = 10
    public static let featuredLimitPerSource = 5

    public let context: CatalogRequestContext
    public let featured: [Section]
    public let recentlyUpdated: [SourceApplicationKey]
    public let categories: [CategoryItem]
    private let operatingSystem: CatalogOSVersion
    private let platform: ReleasePlatformID
    private let cards: [SourceApplicationKey: SourceApplication]

    private init(context: CatalogRequestContext, featured: [Section], recentlyUpdated: [SourceApplicationKey],
                 categories: [CategoryItem], operatingSystem: CatalogOSVersion, platform: ReleasePlatformID,
                 cards: [SourceApplicationKey: SourceApplication]) {
        self.context = context
        self.featured = featured
        self.recentlyUpdated = recentlyUpdated
        self.categories = categories
        self.operatingSystem = operatingSystem
        self.platform = platform
        self.cards = cards
    }

    public static func project(_ sources: [Source], context: CatalogRequestContext,
                               operatingSystem: CatalogOSVersion, platform: ReleasePlatformID,
                               locale: Locale, clock: any MonotonicClock) throws -> Self {
        let admitted = try SearchCategoryAndSorting.validatedVisibleSources(sources.map(\.catalog), context: context,
            operatingSystem: operatingSystem, platform: platform, sourceID: nil, clock: clock)
        let metadata = Dictionary(uniqueKeysWithValues: sources.map { ($0.catalog.observation.sourceID, $0) })
        var featured: [Section] = []
        var all: [SearchCategoryAndSorting.Entry] = []
        var representatives: [SearchCategoryAndSorting.Category: SearchCategoryAndSorting.Entry] = [:]
        for source in admitted {
            let id = source.observation.sourceID
            let owner = metadata[id]
            guard let owner, !source.entries.isEmpty else { continue }
            let byBundle = Dictionary(uniqueKeysWithValues: source.entries.map {
                ($0.application.key.originalBundleID, $0.application.key)
            })
            let specified = owner.featured?.compactMap { byBundle[$0] }
            let ranks = Dictionary(uniqueKeysWithValues: (specified ?? []).enumerated().map { ($0.element, $0.offset) })
            let ordered = try source.entries.sorted { lhs, rhs in
                try check(context, clock)
                let left = lhs.application.key
                let right = rhs.application.key
                let leftInstalled = owner.installed.contains(left)
                let rightInstalled = owner.installed.contains(right)
                if leftInstalled != rightInstalled { return !leftInstalled }
                let leftRank = ranks[left] ?? Int.max
                let rightRank = ranks[right] ?? Int.max
                if leftRank != rightRank { return leftRank < rightRank }
                if lhs.feedOrder != rhs.feedOrder { return lhs.feedOrder < rhs.feedOrder }
                return left.originalBundleID.rawValue < right.originalBundleID.rawValue
            }
            featured.append(.init(sourceID: id, applications: ordered.prefix(featuredLimitPerSource).map(\.application.key),
                publisherSelection: specified,
                hasUninstalledApps: source.entries.contains { !owner.installed.contains($0.application.key) }))
            for entry in source.entries {
                try check(context, clock)
                all.append(entry)
                let category = entry.category
                if let previous = representatives[category], !categoryPrecedes(entry, previous) { continue }
                representatives[category] = entry
            }
        }
        featured.sort { lhs, rhs in
            if lhs.hasUninstalledApps != rhs.hasUninstalledApps { return lhs.hasUninstalledApps }
            return lhs.sourceID.rawValue.uuidString < rhs.sourceID.rawValue.uuidString
        }
        let recent = try all.sorted { lhs, rhs in
            try check(context, clock)
            return SearchCategoryAndSorting.precedes(lhs, rhs, sorting: .lastUpdated, locale: locale)
        }.prefix(recentLimit).map(\.application.key)
        let categories = representatives.keys.sorted { lhs, rhs in
            if lhs == .other || rhs == .other { return rhs == .other && lhs != .other }
            return lhs.rawValue < rhs.rawValue
        }.compactMap { category in
            representatives[category].map { CategoryItem(category: category, representative: $0.application.key) }
        }
        let displayed = Set(featured.flatMap(\.applications)).union(recent)
        let cards = Dictionary(uniqueKeysWithValues: all.filter { displayed.contains($0.application.key) }
            .map { ($0.application.key, $0.application) })
        try check(context, clock)
        return Self(context: context, featured: featured, recentlyUpdated: Array(recent), categories: categories,
                    operatingSystem: operatingSystem, platform: platform, cards: cards)
    }

    /// The caller obtains current details through the existing catalog port using this exact key.
    /// Release selection and any install still use the standard owner workflow and separate consent.
    public func detailQuery(for key: SourceApplicationKey, context action: CatalogRequestContext,
                            clock: any MonotonicClock) throws -> ReleaseQuery {
        try Self.check(action, clock)
        guard let app = cards[key] else { throw Self.failure(.unavailable, action) }
        let scope = try Scope(installationID: context.scope.installationID, accountID: context.scope.accountID,
            teamID: context.scope.teamID, deviceID: context.scope.deviceID, appID: .catalog(key), sourceID: key.sourceID)
        try action.validate(currentScope: scope, currentGenerations: context.generations,
            currentSourceGeneration: app.revision.sourceGeneration, at: clock.now())
        return try ReleaseQuery(sourceApplication: key, targetOS: operatingSystem, platform: platform,
                                catalogRevision: app.revision, context: action)
    }

    private static func categoryPrecedes(_ lhs: SearchCategoryAndSorting.Entry, _ rhs: SearchCategoryAndSorting.Entry) -> Bool {
        let a = lhs.application
        let b = rhs.application
        let categoryA = a.category?.value ?? ""
        let categoryB = b.category?.value ?? ""
        if categoryA != categoryB { return categoryA < categoryB }
        if a.key.originalBundleID != b.key.originalBundleID {
            return a.key.originalBundleID.rawValue < b.key.originalBundleID.rawValue
        }
        return a.key.sourceID.rawValue.uuidString < b.key.sourceID.rawValue.uuidString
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

    public var description: String { "FeaturedAndRecentlyUpdated(<redacted>)" }
    public var debugDescription: String { description }
}
