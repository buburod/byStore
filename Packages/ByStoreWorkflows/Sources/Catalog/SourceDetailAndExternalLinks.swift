@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// Source detail for an admitted preview or one complete committed catalog observation.
@_spi(PrivateStore)
public struct SourceDetailAndExternalLinks: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public typealias Read = @Sendable (CatalogRequestContext) async throws
        -> (source: CatalogSourceRecord, applications: [SourceApplication])
    public typealias Reload = @Sendable (CatalogRequestContext) async throws -> Self

    public enum WebPresentation: Hashable, Sendable {
        case inApp
        case systemBrowser
    }

    /// Produced only after selection and a fresh owner read. The presentation owns the handoff.
    public struct WebsiteDestination: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let url: URL
        public let origin: String
        public let presentation: WebPresentation

        fileprivate init(url: URL, origin: String, presentation: WebPresentation) {
            self.url = url
            self.origin = origin
            self.presentation = presentation
        }

        public var description: String { "SourceDetailAndExternalLinks.WebsiteDestination(<redacted>)" }
        public var debugDescription: String { description }
    }

    private enum Observation: Equatable, Sendable {
        case preview(UUID)
        case committed(revision: UInt64)
    }

    public let context: CatalogRequestContext
    public let revision: CatalogRevision
    public let metadata: CatalogSourceMetadata?
    public let applications: [SourceApplication]
    public let featuredApplications: [SourceApplication]
    public let trust: SourceTrustChoice?
    private let observation: Observation

    public var icon: CatalogArtwork? { metadata?.icon ?? applications.first?.icon }
    public var header: CatalogArtwork? { metadata?.header ?? icon }
    public var descriptionText: AttributedString? {
        metadata?.localizedDescription.map { AttributedString($0.value) }
    }

    private init(context: CatalogRequestContext, revision: CatalogRevision, metadata: CatalogSourceMetadata?,
                 applications: [SourceApplication], featured: [OriginalBundleID]?, trust: SourceTrustChoice?,
                 observation: Observation) {
        self.context = context
        self.revision = revision
        self.metadata = metadata
        self.applications = applications
        self.trust = trust
        self.observation = observation
        let selected: [SourceApplication]
        if let featured {
            let byID = Dictionary(uniqueKeysWithValues: applications.map { ($0.key.originalBundleID, $0) })
            selected = featured.compactMap { byID[$0] }
        } else {
            selected = applications
        }
        featuredApplications = Array(selected.prefix(FeaturedAndRecentlyUpdated.featuredLimitPerSource))
    }

    /// Previews remain transient and are checked against the existing source admission owner.
    public static func preview(_ addition: ValidatedSourceAddition, context: CatalogRequestContext,
                               owner: SourceAddValidation, clock: any MonotonicClock) async throws -> Self {
        try check(context, clock)
        try await owner.validatePending(addition, context: context)
        try check(context, clock)
        let corpus = addition.corpus
        return Self(context: context, revision: corpus.revision, metadata: corpus.metadata,
                    applications: corpus.applications, featured: corpus.featuredApps, trust: nil,
                    observation: .preview(addition.candidate.id))
    }

    public static func load(_ context: CatalogRequestContext, clock: any MonotonicClock, read: Read) async throws -> Self {
        try check(context, clock)
        guard let id = context.scope.sourceID, context.scope.appID == nil else {
            throw failure(.staleGeneration, context)
        }
        do {
            let (source, applications) = try await read(context)
            try check(context, clock)
            guard source.id == id, source.installationID == context.scope.installationID,
                  source.generation == context.sourceGeneration else {
                throw failure(.staleGeneration, context)
            }
            guard !source.tombstoned, source.trust != .blocked, let revision = source.lastGood else {
                throw failure(.unavailable, context)
            }
            guard applications.count == source.applications.count,
                  applications.map(\.key) == source.applications,
                  applications.allSatisfy({ $0.revision == revision }) else {
                throw failure(.integrityFailure, context)
            }
            return Self(context: context, revision: revision, metadata: source.metadata,
                        applications: applications, featured: source.featuredApps, trust: source.trust,
                        observation: .committed(revision: source.revision))
        } catch {
            try check(context, clock)
            throw readFailure(error, context)
        }
    }

    /// Resolve the selected committed app through the existing catalog detail and release workflow.
    public func detailQuery(for key: SourceApplicationKey, operatingSystem: CatalogOSVersion, platform: ReleasePlatformID,
                            context action: CatalogRequestContext, clock: any MonotonicClock) throws -> ReleaseQuery {
        try Self.check(action, clock)
        guard case .committed = observation, applications.contains(where: { $0.key == key }) else {
            throw Self.failure(.unavailable, action)
        }
        let scope = try Scope(installationID: context.scope.installationID, accountID: context.scope.accountID,
            teamID: context.scope.teamID, deviceID: context.scope.deviceID, appID: .catalog(key), sourceID: revision.sourceID)
        try action.validate(currentScope: scope, currentGenerations: context.generations,
                            currentSourceGeneration: revision.sourceGeneration, at: clock.now())
        return try ReleaseQuery(sourceApplication: key, targetOS: operatingSystem, platform: platform,
                                catalogRevision: revision, context: action)
    }

    /// The caller invokes this after the user selects the website. Reload through the same
    /// M09 preview or committed reader before handing the exact URL to the selected browser.
    public func websiteDestination(presentation: WebPresentation = .inApp, context action: CatalogRequestContext,
                                   clock: any MonotonicClock, reload: Reload) async throws -> WebsiteDestination? {
        try action.validate(currentScope: context.scope, currentGenerations: context.generations,
                            currentSourceGeneration: context.sourceGeneration, at: clock.now())
        guard let url = metadata?.website else { return nil }
        let current: Self
        do {
            current = try await reload(action)
        } catch {
            try Self.check(action, clock)
            throw Self.readFailure(error, action)
        }
        try action.validate(currentScope: context.scope, currentGenerations: context.generations,
                            currentSourceGeneration: context.sourceGeneration, at: clock.now())
        guard current.context == action, current.observation == observation, current.revision == revision,
              current.metadata?.website == url else {
            throw Self.failure(.staleGeneration, action)
        }
        return try Self.browserDestination(url, presentation: presentation, context: action)
    }

    static func browserDestination(_ url: URL, presentation: WebPresentation,
                                   context: CatalogRequestContext) throws -> WebsiteDestination {
        let identity = try SourceURLIdentity(normalizing: url)
        guard let normalizedURL = identity.requestURL,
              var origin = URLComponents(url: normalizedURL, resolvingAgainstBaseURL: false) else {
            throw failure(.invalidInput, context)
        }
        origin.path = ""
        origin.query = nil
        origin.fragment = nil
        guard let display = origin.string else { throw failure(.invalidInput, context) }
        return WebsiteDestination(url: url, origin: display, presentation: presentation)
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

    public var description: String { "SourceDetailAndExternalLinks(<redacted>)" }
    public var debugDescription: String { description }
}
