import ByStoreDomain
import Foundation

/// A store-independent query over the catalog owner's immutable source and release observations.
public struct SearchCategoryAndSorting: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Category: String, CaseIterable, Hashable, Sendable {
        case developer
        case entertainment
        case games
        case lifestyle
        case photoVideo = "photo-video"
        case social
        case utilities
        case other
    }

    /// The caller supplies feed position and the latest supported release from the same observation.
    public struct Entry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let application: SourceApplication
        public let feedOrder: UInt32
        public let latestSupportedRelease: ReleaseDescriptor?

        public init(application: SourceApplication, feedOrder: UInt32,
                    latestSupportedRelease: ReleaseDescriptor? = nil) {
            self.application = application
            self.feedOrder = feedOrder
            self.latestSupportedRelease = latestSupportedRelease
        }

        public var category: Category { application.category.flatMap { Category(rawValue: $0.value) } ?? .other }

        public var description: String { "CatalogSearchEntry(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Source: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let context: CatalogRequestContext
        public let observation: CatalogObservation
        public let trust: SourceTrustChoice
        public let entries: [Entry]

        public init(context: CatalogRequestContext, observation: CatalogObservation, trust: SourceTrustChoice, entries: [Entry]) {
            self.context = context
            self.observation = observation
            self.trust = trust
            self.entries = entries
        }

        public var description: String { "CatalogSearchSource(<redacted>)" }
        public var debugDescription: String { description }
    }

    public let context: CatalogRequestContext
    public let configurationRevision: ConfigurationRevision
    public let appliedSorting: M09AppSorting
    public let entries: [Entry]
    /// Available categories within the selected source scope, independent of the current text and category filters.
    public let availableCategories: [Category]

    private init(context: CatalogRequestContext, configurationRevision: ConfigurationRevision,
                 appliedSorting: M09AppSorting, entries: [Entry], availableCategories: [Category]) {
        self.context = context
        self.configurationRevision = configurationRevision
        self.appliedSorting = appliedSorting
        self.entries = entries
        self.availableCategories = availableCategories
    }

    public static func query(
        sources: [Source],
        context: CatalogRequestContext,
        configuration: M09GlobalConfiguration,
        operatingSystem: CatalogOSVersion,
        platform: ReleasePlatformID,
        searchText: String = "",
        sourceID: SourceID? = nil,
        category: Category? = nil,
        sorting requestedSort: M09AppSorting? = nil,
        localizedCategories: [Category: CatalogText] = [:],
        locale: Locale,
        clock: any MonotonicClock
    ) throws -> Self {
        try context.validate(currentScope: context.scope, currentGenerations: context.generations,
            currentSourceGeneration: context.sourceGeneration, at: clock.now())
        guard context.scope.appID == nil, configuration.scope.kind == .global,
              configuration.scope.identity.installationID == context.scope.installationID,
              (context.scope.sourceID == nil || sourceID == nil || context.scope.sourceID == sourceID) else {
            throw failure(.staleGeneration, context)
        }

        let terms = try searchTerms(searchText, locale: locale, context: context)
        let selected = sourceID ?? context.scope.sourceID
        let preference = requestedSort ?? configuration.preferredAppSorting
        let sorting: M09AppSorting = preference == .default && selected == nil ? .lastUpdated : preference
        let visible = try validatedVisibleSources(sources, context: context,
            operatingSystem: operatingSystem, platform: platform, sourceID: sourceID, clock: clock)
        var categories = Set<Category>()
        var results: [Entry] = []
        for source in visible {
            for entry in source.entries {
                try check(context, clock)
                categories.insert(entry.category)
                guard category == nil || category == entry.category,
                      try matches(terms, app: entry.application, locale: locale, context: context, clock: clock) else { continue }
                results.append(entry)
            }
        }

        let entries = try results.sorted { lhs, rhs in
            try check(context, clock)
            return precedes(lhs, rhs, sorting: sorting, locale: locale)
        }
        let sortedCategories = categories.sorted { lhs, rhs in
            if lhs == .other || rhs == .other { return rhs == .other && lhs != .other }
            let left = localizedCategories[lhs]?.value ?? lhs.rawValue
            let right = localizedCategories[rhs]?.value ?? rhs.rawValue
            let order = left.compare(right, options: [.numeric], locale: locale)
            return order == .orderedSame ? lhs.rawValue < rhs.rawValue : order == .orderedAscending
        }
        try check(context, clock)
        return Self(context: context, configurationRevision: configuration.revision, appliedSorting: sorting,
                    entries: entries, availableCategories: sortedCategories)
    }

    /// Shared admission for catalog collections and search. Each supplied row belongs to the
    /// exact current observation even when a view will exclude that row.
    static func validatedVisibleSources(_ sources: [Source], context: CatalogRequestContext,
                                        operatingSystem: CatalogOSVersion, platform: ReleasePlatformID,
                                        sourceID: SourceID?, clock: any MonotonicClock) throws -> [Source] {
        try check(context, clock)
        guard context.scope.appID == nil,
              (context.scope.sourceID == nil || sourceID == nil || context.scope.sourceID == sourceID) else {
            throw failure(.staleGeneration, context)
        }
        let selected = sourceID ?? context.scope.sourceID
        var sourcesSeen = Set<SourceID>()
        var appsSeen = Set<SourceApplicationKey>()
        var identitiesSeen = Set<SourceAppID>()
        var result: [Source] = []

        for source in sources {
            let id = source.observation.sourceID
            let expectedScope = try Scope(installationID: context.scope.installationID, accountID: context.scope.accountID,
                teamID: context.scope.teamID, deviceID: context.scope.deviceID, sourceID: id)
            let current = source.context
            guard context.scope.sourceID == nil || context.scope.sourceID == id,
                  current.operation == context.operation, current.deadline.instant <= context.deadline.instant,
                  context.scope.sourceID == nil || current.sourceGeneration == context.sourceGeneration else {
                throw failure(.staleGeneration, context)
            }
            try current.validate(currentScope: expectedScope, currentGenerations: context.generations,
                currentSourceGeneration: source.observation.lastGoodRevision?.sourceGeneration ?? current.sourceGeneration,
                at: clock.now())
            guard sourcesSeen.insert(id).inserted, source.entries.count < OwnerMutationPlan.maximumMutations else {
                throw failure(.integrityFailure, context)
            }
            for entry in source.entries {
                try check(context, clock)
                let app = entry.application
                guard app.key.sourceID == id, app.revision == source.observation.lastGoodRevision else {
                    throw failure(.staleGeneration, context)
                }
                guard appsSeen.insert(app.key).inserted, identitiesSeen.insert(app.id).inserted else {
                    throw failure(.integrityFailure, context)
                }
                if let release = entry.latestSupportedRelease {
                    guard release.publishedAt?.timeIntervalSinceReferenceDate.isFinite != false else {
                        throw failure(.invalidInput, context)
                    }
                    guard release.sourceAppID == app.id, release.key.sourceApplication == app.key,
                          release.catalogRevision == app.revision, release.key.platform == platform,
                          release.operatingSystems.contains(operatingSystem) else {
                        throw failure(.staleGeneration, context)
                    }
                }
            }
            if source.trust != .blocked && (selected == nil || selected == id) { result.append(source) }
        }
        try check(context, clock)
        return result
    }

    private static func searchTerms(_ text: String, locale: Locale, context: CatalogRequestContext) throws -> [String] {
        guard text.utf8.count <= CatalogText.maximumUTF8Count else { throw failure(.invalidInput, context) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard (try? CatalogText(trimmed)) != nil else { throw failure(.invalidInput, context) }
        let folded = trimmed.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.map {
            $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
        }
        return Set(folded.filter { !$0.isEmpty }).sorted()
    }

    private static func matches(_ terms: [String], app: SourceApplication, locale: Locale,
                                context: CatalogRequestContext, clock: any MonotonicClock) throws -> Bool {
        guard !terms.isEmpty else { return true }
        let fields = [app.name.value, app.subtitle?.value, app.developer?.value, app.key.originalBundleID.rawValue]
            .compactMap { $0 }
            .map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale) }
        for term in terms {
            try check(context, clock)
            guard fields.contains(where: { $0.range(of: term, options: [.literal]) != nil }) else { return false }
        }
        return true
    }

    static func precedes(_ lhs: Entry, _ rhs: Entry, sorting: M09AppSorting, locale: Locale) -> Bool {
        switch sorting {
        case .default:
            if lhs.feedOrder != rhs.feedOrder { return lhs.feedOrder < rhs.feedOrder }
        case .name:
            break
        case .developer:
            switch (lhs.application.developer?.value, rhs.application.developer?.value) {
            case let (left?, right?):
                let order = left.compare(right, locale: locale)
                if order != .orderedSame { return order == .orderedAscending }
            case (nil, .some): return true
            case (.some, nil): return false
            case (nil, nil): break
            }
        case .lastUpdated:
            switch (lhs.latestSupportedRelease?.publishedAt, rhs.latestSupportedRelease?.publishedAt) {
            case let (left?, right?) where left != right: return left > right
            case (nil, .some): return false
            case (.some, nil): return true
            default: break
            }
        }
        let a = lhs.application
        let b = rhs.application
        let nameOrder = a.name.value.compare(b.name.value, locale: locale)
        if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
        let left = a.key.originalBundleID.rawValue
        let right = b.key.originalBundleID.rawValue
        if left != right { return left < right }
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

    public var description: String { "SearchCategoryAndSorting(<redacted>)" }
    public var debugDescription: String { description }
}
