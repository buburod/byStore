import ByStoreDomain

/// The latest listed and compatible releases for one exact feed track.
public struct CatalogVersionTrack: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let channel: ReleaseTrackID
    public let latestAvailable: ReleaseDescriptor
    public let latestCompatible: ReleaseDescriptor?

    public var isRecognizedChannel: Bool { Self.recognizes(channel.rawValue) }

    static func recognizes(_ channel: String) -> Bool {
        switch channel {
        case "stable", "nightly", "alpha", "local": true
        default: false
        }
    }

    public var compatibleFallback: ReleaseDescriptor? {
        guard isRecognizedChannel, let latestCompatible, latestCompatible.id != latestAvailable.id else { return nil }
        return latestCompatible
    }

    public var description: String { "CatalogVersionTrack(<redacted>)" }
    public var debugDescription: String { description }
}

/// Frozen version and note metadata, available for explicit presentation and release selection.
public struct VersionsAndReleaseNotes: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public typealias ReadHistory = @Sendable (ReleaseQuery) async throws -> [ReleaseDescriptor]

    public let query: ReleaseQuery
    public let configuration: M09ResolvedSourceConfiguration
    public let releases: [ReleaseDescriptor]
    public let tracks: [CatalogVersionTrack]

    public var stableTrack: CatalogVersionTrack? { tracks.first { $0.channel.rawValue == "stable" } }

    /// Supplies the configured candidate track for the catalog owner's selection policy.
    public var configuredBetaTrack: CatalogVersionTrack? {
        guard configuration.isBetaUpdatesEnabled else { return nil }
        return tracks.first { $0.isRecognizedChannel && $0.channel.rawValue == configuration.betaUpdatesTrack }
    }

    private init(query: ReleaseQuery, configuration: M09ResolvedSourceConfiguration,
                 releases: [ReleaseDescriptor], tracks: [CatalogVersionTrack]) {
        self.query = query
        self.configuration = configuration
        self.releases = releases
        self.tracks = tracks
    }

    public static func load(
        _ query: ReleaseQuery,
        application: SourceApplication,
        configuration: M09ResolvedSourceConfiguration,
        clock: any MonotonicClock,
        readHistory: ReadHistory
    ) async throws -> Self {
        let history = try await validatedHistory(query, application: application,
            configuration: configuration, clock: clock, readHistory: readHistory)
        let ordered = history.sorted(by: ReleaseDescriptor.precedesInFeed)
        let grouped = Dictionary(grouping: ordered) { $0.key.trackID }
        var seen = Set<ReleaseTrackID>()
        let tracks = ordered.compactMap { release -> CatalogVersionTrack? in
            let channel = release.key.trackID
            guard seen.insert(channel).inserted else { return nil }
            let compatible = grouped[channel]?.first { $0.operatingSystems.contains(query.targetOS) }
            return CatalogVersionTrack(channel: channel, latestAvailable: release, latestCompatible: compatible)
        }
        return Self(query: query, configuration: configuration,
                    releases: Array(ordered.prefix(Int(query.limit))), tracks: tracks)
    }

    static func validatedHistory(
        _ query: ReleaseQuery,
        application: SourceApplication,
        configuration: M09ResolvedSourceConfiguration,
        clock: any MonotonicClock,
        readHistory: ReadHistory
    ) async throws -> [ReleaseDescriptor] {
        let context = query.context
        try validate(query, clock: clock)
        guard application.key == query.sourceApplication, application.revision == query.catalogRevision,
              configuration.sourceScope.identity.installationID == context.scope.installationID,
              configuration.sourceScope.identity.sourceID == query.sourceApplication.sourceID else {
            throw failure(.staleGeneration, context: context)
        }

        let history: [ReleaseDescriptor]
        do {
            history = try await readHistory(query)
        } catch {
            try validate(query, clock: clock)
            throw Failure.normalized(error, as: .init(domain: .persistence, code: .persistenceFailure,
                phase: .validating, retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead),
                operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
        }
        try validate(query, clock: clock)
        guard history.count <= OwnerMutationPlan.maximumMutations,
              Set(history.map(\.id)).count == history.count,
              Set(history.map(\.key)).count == history.count else {
            throw failure(.integrityFailure, context: context)
        }
        guard history.allSatisfy({ release in
            release.sourceAppID == application.id && release.key.sourceApplication == application.key
                && release.catalogRevision == query.catalogRevision && release.key.platform == query.platform
                && (query.channel.map { $0 == release.key.trackID } ?? true)
        }) else {
            throw failure(.staleGeneration, context: context)
        }

        return history
    }

    private static func validate(_ query: ReleaseQuery, clock: any MonotonicClock) throws {
        let context = query.context
        try context.validate(currentScope: context.scope, currentGenerations: context.generations,
                             currentSourceGeneration: query.catalogRevision.sourceGeneration, at: clock.now())
    }

    private static func failure(_ code: FailureCode, context: CatalogRequestContext) -> Failure {
        Failure(classification: .init(domain: .application, code: code, phase: .validating, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, scope: context.scope)
    }

    public var description: String { "VersionsAndReleaseNotes(<redacted>)" }
    public var debugDescription: String { description }
}
