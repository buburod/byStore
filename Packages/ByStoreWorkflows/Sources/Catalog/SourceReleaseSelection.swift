import ByStoreDomain
import Foundation

/// A revision-bound choice among compatible releases for one source app and platform.
public struct SourceReleaseSelection: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum ReviewReason: Hashable, Sendable {
        case historicalVersion
        case ambiguousPrecedence
        case downgrade
        case explicitTrack
        case unsupportedConfiguredTrack
    }

    public enum Choice: Hashable, Sendable {
        case recommended
        case reviewed(ReleaseID)
    }

    public typealias Select = @Sendable (ReleaseID, TargetCompatibility) async throws -> AcquisitionSpec

    public let target: TargetCompatibility
    public let configuration: M09ResolvedSourceConfiguration
    public let compatibleReleases: [ReleaseDescriptor]
    public let proposedRelease: ReleaseDescriptor
    public let reviewReason: ReviewReason?

    private init(target: TargetCompatibility, configuration: M09ResolvedSourceConfiguration,
                 compatibleReleases: [ReleaseDescriptor], proposedRelease: ReleaseDescriptor, reviewReason: ReviewReason?) {
        self.target = target
        self.configuration = configuration
        self.compatibleReleases = compatibleReleases
        self.proposedRelease = proposedRelease
        self.reviewReason = reviewReason
    }

    public static func prepare(
        _ query: ReleaseQuery,
        application: SourceApplication,
        configuration: M09ResolvedSourceConfiguration,
        target: TargetCompatibility,
        installedRelease: ReleaseDescriptor? = nil,
        clock: any MonotonicClock,
        readHistory: VersionsAndReleaseNotes.ReadHistory
    ) async throws -> Self {
        let context = query.context
        guard target.context == context, target.catalogRevision == query.catalogRevision,
              target.sourceApplication == query.sourceApplication, target.operatingSystem == query.targetOS,
              target.platform == query.platform,
              installedRelease.map({
                  $0.sourceAppID == application.id && $0.key.sourceApplication == query.sourceApplication &&
                      $0.key.platform == query.platform
              }) ?? true else { throw failure(.staleGeneration, context) }

        let configuredTrack = configuration.betaUpdatesTrack
        let beta = configuration.isBetaUpdatesEnabled && CatalogVersionTrack.recognizes(configuredTrack)
            && configuredTrack != "stable" ? configuredTrack : nil
        let requested = query.channel?.rawValue ?? "stable"
        guard requested == "stable" || requested == beta else { throw failure(.unavailable, context) }

        let history = try await VersionsAndReleaseNotes.validatedHistory(query, application: application,
            configuration: configuration, clock: clock, readHistory: readHistory)
        let eligible = history.filter { release in
            let track = release.key.trackID.rawValue
            return (track == "stable" || track == beta) && release.operatingSystems.contains(target.operatingSystem)
        }.sorted(by: ReleaseDescriptor.precedesInFeed)
        let stable = Proposal(eligible.filter { $0.key.trackID.rawValue == "stable" })
        let chosenBeta = beta.flatMap { channel in Proposal(eligible.filter { $0.key.trackID.rawValue == channel }) }

        let selected: Proposal
        let trackReview: ReviewReason?
        if query.channel != nil, requested != "stable", let chosenBeta {
            selected = chosenBeta
            trackReview = .explicitTrack
        } else if let stable {
            // Select the opted-in track by semantic precedence. Build numbers order releases within a track.
            if let chosenBeta, let order = semanticOrder(chosenBeta.release, stable.release), order != .orderedAscending {
                selected = chosenBeta
            } else {
                selected = stable
            }
            trackReview = configuration.isBetaUpdatesEnabled && !CatalogVersionTrack.recognizes(configuredTrack)
                ? .unsupportedConfiguredTrack : nil
        } else if let chosenBeta {
            selected = chosenBeta
            trackReview = .explicitTrack
        } else {
            throw failure(.unavailable, context)
        }

        var reason = trackReview ?? selected.review
        if let installedRelease {
            switch compare(selected.release, installedRelease) {
            case .orderedAscending?: reason = .downgrade
            case nil: reason = reason ?? .ambiguousPrecedence
            case .orderedSame? where selected.release.key != installedRelease.key:
                reason = reason ?? .ambiguousPrecedence
            default: break
            }
        }
        return Self(target: target, configuration: configuration, compatibleReleases: eligible,
            proposedRelease: selected.release, reviewReason: reason)
    }

    /// The M09 owner commits the exact reviewed release through its existing scoped writer.
    public func freeze(_ choice: Choice, clock: any MonotonicClock, using select: Select) async throws -> AcquisitionSpec {
        let context = target.context
        try target.validate(at: clock.now())
        let release: ReleaseDescriptor
        switch choice {
        case .recommended:
            guard reviewReason == nil else { throw Self.failure(.userRejected, context) }
            release = proposedRelease
        case .reviewed(let id):
            guard let exact = compatibleReleases.first(where: { $0.id == id }) else {
                throw Self.failure(.staleGeneration, context)
            }
            release = exact
        }

        let expected = try release.select(for: target, at: clock.now())
        let uncertain = FailureClassification(domain: .persistence, code: .unknownOutcome, phase: .committing,
            retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect)
        let actual: AcquisitionSpec
        do {
            actual = try await select(release.id, target)
        } catch {
            throw Failure.normalized(error, as: uncertain, operationID: context.operation.operationID,
                attemptID: context.operation.attemptID, scope: context.scope)
        }
        guard actual == expected else {
            throw Failure(classification: uncertain, operationID: context.operation.operationID,
                attemptID: context.operation.attemptID, scope: context.scope)
        }
        do {
            try target.validate(at: clock.now())
        } catch let failure as Failure {
            // The selection was recorded. Do not deliver a new acquisition on an expired or cancelled attempt.
            throw Failure(classification: .init(domain: failure.classification.domain, code: failure.code, phase: .committing,
                retry: .afterReconciliation, effectCertainty: .confirmed, recoveryAction: .reconcileEffect),
                operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
        }
        return actual
    }

    private struct Proposal {
        let release: ReleaseDescriptor
        let review: ReviewReason?

        init?(_ candidates: [ReleaseDescriptor]) {
            guard let first = candidates.first else { return nil }
            let versions = candidates.compactMap { release in
                CatalogSemanticVersion(release.key.version.rawValue).map { (release: release, version: $0) }
            }
            guard versions.count == candidates.count,
                  let highest = versions.max(by: { $0.version.compare(to: $1.version) == .orderedAscending }) else {
                release = candidates.sorted(by: SourceReleaseSelection.precedesInHistoricalFeed).first ?? first
                review = .historicalVersion
                return
            }
            let tied = versions.filter { $0.version.compare(to: highest.version) == .orderedSame }.map(\.release)
            if tied.count == 1 {
                release = highest.release
                review = nil
                return
            }

            let builds = tied.compactMap { release in
                release.key.build.flatMap { CatalogReleaseNumber.buildComponents($0.rawValue) }
                    .map { (release: release, components: $0) }
            }
            if builds.count == tied.count,
               let highestBuild = builds.max(by: { catalogComponentOrder($0.components, $1.components) == .orderedAscending }) {
                let peers = builds.filter { catalogComponentOrder($0.components, highestBuild.components) == .orderedSame }
                release = peers.first?.release ?? highestBuild.release
                review = peers.count == 1 ? nil : .ambiguousPrecedence
            } else {
                release = tied.first ?? highest.release
                review = .ambiguousPrecedence
            }
        }
    }

    private static func precedesInHistoricalFeed(_ lhs: ReleaseDescriptor, _ rhs: ReleaseDescriptor) -> Bool {
        if let left = lhs.publishedAt, let right = rhs.publishedAt, left != right { return left > right }
        if (lhs.publishedAt != nil) != (rhs.publishedAt != nil) { return lhs.publishedAt != nil }
        return ReleaseDescriptor.precedesInFeed(lhs, rhs)
    }

    private static func semanticOrder(_ lhs: ReleaseDescriptor, _ rhs: ReleaseDescriptor) -> ComparisonResult? {
        guard let left = CatalogSemanticVersion(lhs.key.version.rawValue),
              let right = CatalogSemanticVersion(rhs.key.version.rawValue) else { return nil }
        return left.compare(to: right)
    }

    private static func compare(_ lhs: ReleaseDescriptor, _ rhs: ReleaseDescriptor) -> ComparisonResult? {
        precedence(lhs, relativeToVersion: rhs.key.version.rawValue, build: rhs.key.build?.rawValue)
    }

    /// The installed owner can compare a live version/build without inventing a catalog descriptor.
    static func precedence(_ release: ReleaseDescriptor, relativeToVersion version: String, build: String?) -> ComparisonResult? {
        guard let candidate = CatalogSemanticVersion(release.key.version.rawValue),
              let installed = CatalogSemanticVersion(version) else { return nil }
        let order = candidate.compare(to: installed)
        guard order == .orderedSame else { return order }
        if release.key.build?.rawValue == build { return .orderedSame }
        guard let proposed = release.key.build.flatMap({ CatalogReleaseNumber.buildComponents($0.rawValue) }),
              let current = build.flatMap(CatalogReleaseNumber.buildComponents) else { return nil }
        return catalogComponentOrder(proposed, current)
    }

    private static func failure(_ code: FailureCode, _ context: CatalogRequestContext) -> Failure {
        Failure(classification: .init(domain: code == .userRejected ? .authorization : .application, code: code,
            phase: .validating, retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }

    public var description: String { "SourceReleaseSelection(<redacted>)" }
    public var debugDescription: String { description }
}
