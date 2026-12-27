import ByStoreDomain
import Foundation

/// The app and compatible releases from one source revision, ready for presentation.
public struct CatalogAppMetadata: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public typealias ReadApplication = @Sendable (SourceApplicationKey, CatalogRequestContext) async throws -> SourceApplication?
    public typealias ReadReleases = @Sendable (ReleaseQuery) async throws -> [ReleaseDescriptor]

    public let query: ReleaseQuery
    public let application: SourceApplication
    public let compatibleReleases: [ReleaseDescriptor]

    /// Source descriptions are displayed verbatim, with no attributed links, images, or markup.
    public var displayDescription: AttributedString? {
        application.localizedDescription.map { AttributedString($0.value) }
    }

    private init(query: ReleaseQuery, application: SourceApplication, compatibleReleases: [ReleaseDescriptor]) {
        self.query = query
        self.application = application
        self.compatibleReleases = compatibleReleases
    }

    public static func load(
        _ query: ReleaseQuery,
        clock: any MonotonicClock,
        readApplication: ReadApplication,
        readReleases: ReadReleases
    ) async throws -> Self? {
        let context = query.context
        do {
            try validate(context, for: query, clock: clock)
            let current = try await readApplication(query.sourceApplication, context)
            try validate(context, for: query, clock: clock)
            guard let application = current else { return nil }
            guard application.key == query.sourceApplication, application.revision == query.catalogRevision else {
                throw failure(.staleGeneration, context: context)
            }
            let releases = try await readReleases(query)
            try validate(context, for: query, clock: clock)
            guard releases.count <= Int(query.limit),
                  Set(releases.map(\.id)).count == releases.count,
                  Set(releases.map(\.key)).count == releases.count else {
                throw failure(.integrityFailure, context: context)
            }
            guard releases.allSatisfy({ release in
                release.sourceAppID == application.id && release.key.sourceApplication == application.key
                    && release.catalogRevision == query.catalogRevision && release.key.platform == query.platform
                    && (query.channel.map { $0 == release.key.trackID } ?? true)
                    && release.operatingSystems.contains(query.targetOS)
            }) else {
                throw failure(.staleGeneration, context: context)
            }
            return Self(query: query, application: application, compatibleReleases: releases)
        } catch {
            try validate(context, for: query, clock: clock)
            throw Failure.normalized(error, as: .init(domain: .persistence, code: .persistenceFailure,
                phase: .validating, retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead),
                operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
        }
    }

    /// The existing M08 owner still validates and retains the bytes for this exact icon.
    public func iconContent(for artifact: ArtifactRef, rootID: UUID) throws -> CatalogCachedContent? {
        guard let artwork = application.icon else { return nil }
        let key = try CatalogCacheContentKey(sourceID: application.key.sourceID, url: artwork.url, kind: .icon,
                                             contentDigest: artifact.id.digest)
        return try CatalogCachedContent(key: key, revision: application.revision, rootID: rootID,
                                        artifact: artifact, accessibilityLabel: artwork.accessibilityLabel ?? application.name)
    }

    public func withCachedIcon<Image: Sendable, Result: Sendable>(
        _ content: CatalogCachedContent,
        context: CatalogRequestContext,
        cache: CatalogIconAndMarkdownCache<Image>,
        clock: any MonotonicClock,
        use: @Sendable (Image, CatalogText, CatalogFreshness) async throws -> Result
    ) async throws -> Result? {
        try Self.validate(context, for: query, clock: clock)
        guard content.revision == application.revision else { throw Self.failure(.staleGeneration, context: context) }
        guard let expected = try iconContent(for: content.artifact, rootID: content.rootID),
              let label = expected.accessibilityLabel else { return nil }
        return try await cache.withCached(content, expected: expected.key, context: context) { value, freshness in
            try Self.validate(context, for: query, clock: clock)
            guard case .icon(let image, _) = value else { throw Self.failure(.integrityFailure, context: context) }
            return try await use(image, label, freshness)
        }
    }

    private static func validate(_ context: CatalogRequestContext, for query: ReleaseQuery,
                                 clock: any MonotonicClock) throws {
        try context.validate(currentScope: query.context.scope, currentGenerations: query.context.generations,
                             currentSourceGeneration: query.catalogRevision.sourceGeneration, at: clock.now())
    }

    private static func failure(_ code: FailureCode, context: CatalogRequestContext) -> Failure {
        Failure(classification: .init(domain: .application, code: code, phase: .validating, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, scope: context.scope)
    }

    public var description: String { "CatalogAppMetadata(<redacted>)" }
    public var debugDescription: String { description }
}
