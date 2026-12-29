@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// A bounded anonymous transport response. The owning preview validates the full redirect record.
@_spi(PrivateStore)
public struct SourceFeedResponse: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let data: Data
    public let finalURL: URL
    public let redirects: [SourceRedirectEvidence]
    public let validators: CatalogHTTPValidators?

    public init(data: Data, finalURL: URL, redirects: [SourceRedirectEvidence] = [],
                validators: CatalogHTTPValidators? = nil) {
        self.data = data
        self.finalURL = finalURL
        self.redirects = redirects
        self.validators = validators
    }

    public var description: String { "SourceFeedResponse(<redacted>)" }
    public var debugDescription: String { description }
}

/// The owner stages the exact validated body and its initial corpus, without publishing either.
@_spi(PrivateStore)
public struct ValidatedSourceAddition: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let candidate: SourceCandidate
    public let sourceID: SourceID
    public let feed: DecodedCatalogSource
    fileprivate let originalURL: URL
    let corpus: CatalogCorpus
    fileprivate let expected: StoreRevision
    fileprivate let attempt: SourceAdmissionAttempt

    fileprivate init(candidate: SourceCandidate, sourceID: SourceID, feed: DecodedCatalogSource,
                     originalURL: URL, corpus: CatalogCorpus, expected: StoreRevision) {
        self.candidate = candidate
        self.sourceID = sourceID
        self.feed = feed
        self.originalURL = originalURL
        self.corpus = corpus
        self.expected = expected
        attempt = SourceAdmissionAttempt()
    }

    public var description: String { "ValidatedSourceAddition(<redacted>)" }
    public var debugDescription: String { description }
}

/// Exposes a new source only after the authoritative writer confirms the exact commit.
@_spi(PrivateStore)
public struct SourceAdmissionResult: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let proposedSourceID: SourceID
    public let receipt: CommitReceipt

    public var admittedSourceID: SourceID? {
        switch receipt.disposition {
        case .committed: proposedSourceID
        case .unknown: nil
        }
    }

    public var description: String { "SourceAdmissionResult(<redacted>)" }
    public var debugDescription: String { description }
}

@_spi(PrivateStore)
public struct SourceAddValidation: Sendable {
    public typealias Observe = @Sendable (CatalogRequestContext) async throws -> (revision: StoreRevision, registry: CatalogRegistryRecord)
    public typealias Fetch = @Sendable (SourceInput, FetchPolicy) async throws -> SourceFeedResponse
    public typealias Publish = @Sendable (SourceID, URL, SourceCandidate, SourceConsent, StoreRevision, UUID, CatalogCorpus) async throws -> CommitReceipt

    private let installation: InstallationID
    private let clock: any MonotonicClock
    private let observe: Observe
    private let fetch: Fetch
    private let publish: Publish

    public init(installation: InstallationID, clock: any MonotonicClock, observe: @escaping Observe,
                fetch: @escaping Fetch, publish: @escaping Publish) {
        self.installation = installation
        self.clock = clock
        self.observe = observe
        self.fetch = fetch
        self.publish = publish
    }

    public func preview(_ input: SourceInput, policy: FetchPolicy,
                        sourceID: SourceID = SourceID(UUID())) async throws -> ValidatedSourceAddition {
        let context = input.context
        try check(context)
        guard context == policy.context, policy.expectedRevision == 0 else {
            throw sourceAdmissionFailure(.staleGeneration, context)
        }
        let requested = try SourceURLIdentity(normalizing: input.url)
        let baseline = try await current(context)
        try validateAvailability([requested], sourceID: sourceID, registry: baseline.registry, context: context)

        let response: SourceFeedResponse
        do {
            response = try await fetch(input, policy)
        } catch {
            try check(context)
            if let error = error as? Failure { throw error }
            throw sourceAdmissionFailure(.transportFailure, context)
        }
        try check(context)
        let final = try validatedCatalogFeedRoute(requested: requested, finalURL: response.finalURL,
            redirects: response.redirects, policy: policy)
        let identities = [requested] + response.redirects.map(\.to)
        let decoded = try ConditionalSourceFlavorValidation.decodeForAdmission(response.data, input: input, policy: policy, clock: clock)
        let schema = try LegacyAndModernSourceFormats.digest(Data(String(decoded.schemaVersion).utf8))
        let candidate = try SourceCandidate(id: UUID(), revision: decoded.payloadDigest, requestIdentity: requested,
            finalIdentity: final, redirects: response.redirects, schemaDigest: schema, declaredGroupID: decoded.groupID,
            validation: decoded.validation, context: context)
        let latest = try await current(context)
        try validateAvailability(identities, sourceID: sourceID, registry: latest.registry, context: context)
        guard latest.revision == baseline.revision else { throw sourceAdmissionFailure(.staleGeneration, context) }
        let revision = CatalogRevision(sourceID: sourceID, revision: 1, sourceGeneration: context.sourceGeneration,
            corpusDigest: decoded.payloadDigest)
        let corpus = try Self.projectCorpus(decoded, revision: revision, schema: schema,
                                           validators: policy.responseCachingDisabled ? nil : response.validators,
                                           maximumEntries: (OwnerMutationPlan.maximumMutations - 2) / 2)
        try check(context)
        return ValidatedSourceAddition(candidate: candidate, sourceID: sourceID, feed: decoded,
                                       originalURL: input.url, corpus: corpus, expected: baseline.revision)
    }

    public func add(_ addition: ValidatedSourceAddition, consent: SourceConsent, batchID: UUID) async throws
        -> SourceAdmissionResult {
        let candidate = addition.candidate
        let context = candidate.context
        try check(context)
        try validate(consent, candidate: candidate)
        try await validatePending(addition, context: context)
        let admitted = await addition.attempt.consume()
        try check(context)
        guard admitted else { throw sourceAdmissionFailure(.unavailable, context) }
        try validate(consent, candidate: candidate)
        do {
            let committed = try await publish(addition.sourceID, addition.originalURL, candidate, consent,
                                              addition.expected, batchID, addition.corpus)
            guard committed.batchID == batchID, committed.expectedRevision == addition.expected else {
                throw sourceAdmissionFailure(.unknownOutcome, context)
            }
            return SourceAdmissionResult(proposedSourceID: addition.sourceID, receipt: committed)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw sourceAdmissionFailure(.unknownOutcome, context)
        }
    }

    func validatePending(_ addition: ValidatedSourceAddition, context: CatalogRequestContext) async throws {
        let candidate = addition.candidate
        let original = candidate.context
        try context.validate(currentScope: original.scope, currentGenerations: original.generations,
                             currentSourceGeneration: original.sourceGeneration, at: clock.now())
        let observed = try await current(context)
        try candidate.validate(currentScope: context.scope, currentGenerations: context.generations,
                               currentSourceGeneration: context.sourceGeneration, at: clock.now())
        try validateAvailability([candidate.requestIdentity] + candidate.redirects.map(\.to), sourceID: addition.sourceID,
                                 registry: observed.registry, context: context)
        guard observed.revision == addition.expected else { throw sourceAdmissionFailure(.staleGeneration, context) }
    }

    private func current(_ context: CatalogRequestContext) async throws
        -> (revision: StoreRevision, registry: CatalogRegistryRecord) {
        try check(context)
        let state: (revision: StoreRevision, registry: CatalogRegistryRecord)
        do {
            state = try await observe(context)
        } catch let error as Failure {
            throw error
        } catch {
            try check(context)
            throw sourceAdmissionFailure(.persistenceFailure, context)
        }
        try check(context)
        let expected = try Scope(installationID: installation)
        guard state.revision.scope == expected, state.revision.generations == ContextGenerations(),
              state.registry.installationID == installation else { throw sourceAdmissionFailure(.staleGeneration, context) }
        return state
    }

    private func validateAvailability(_ identities: [SourceURLIdentity], sourceID: SourceID,
                                      registry: CatalogRegistryRecord, context: CatalogRequestContext) throws {
        if let discovered = registry.discovery, identities.contains(where: discovered.blocks) {
            throw sourceAdmissionFailure(.userRejected, context)
        }
        guard !registry.entries.contains(where: { entry in
            entry.sourceID == sourceID || identities.contains(where: {
                entry.identities.accepts($0) || entry.finalIdentity.normalizedURL == $0.normalizedURL
            })
        }) else { throw sourceAdmissionFailure(.duplicateIdentity, context) }
    }

    private func validate(_ consent: SourceConsent, candidate: SourceCandidate) throws {
        let context = candidate.context
        try consent.validate(for: candidate, currentScope: context.scope, currentGenerations: context.generations,
                             currentSourceGeneration: context.sourceGeneration, at: clock.now())
    }

    private func check(_ context: CatalogRequestContext) throws {
        if Task.isCancelled { throw sourceAdmissionFailure(.cancelled, context) }
        if context.deadline.isExpired(at: clock.now()) { throw sourceAdmissionFailure(.deadlineExceeded, context) }
        guard context.scope.installationID == installation, context.scope.sourceID == nil,
              context.scope.appID == nil, context.sourceGeneration.rawValue > 0 else {
            throw sourceAdmissionFailure(.staleGeneration, context)
        }
    }

    static func projectCorpus(_ feed: DecodedCatalogSource, revision: CatalogRevision, schema: SHA256Digest,
                              validators: CatalogHTTPValidators?,
                              maximumEntries: Int = OwnerMutationPlan.maximumMutations - 1) throws -> CatalogCorpus {
        let eligibleReleases = feed.apps.reduce(0) { $0 + ($1.containsIOSMetadata ? $1.releases.count : 0) }
        guard feed.apps.count + eligibleReleases <= maximumEntries, revision.corpusDigest == feed.payloadDigest,
              revision.sourceGeneration == feed.context.sourceGeneration else {
            throw sourceAdmissionFailure(.invalidInput, feed.context)
        }
        var applications: [SourceApplication] = []
        var releases: [ReleaseDescriptor] = []
        for app in feed.apps {
            let id = SourceAppID(UUID())
            let key = SourceApplicationKey(sourceID: revision.sourceID, originalBundleID: app.bundleID)
            let news = feed.news.filter { $0.appBundleID == app.bundleID }.map(\.item)
            applications.append(try SourceApplication(id: id, key: key, revision: revision, name: app.name,
                developer: app.developer, subtitle: app.subtitle, localizedDescription: app.summary,
                category: app.category, icon: app.icon,
                permissions: app.entitlements + app.privacy, screenshots: app.screenshots.map(\.artwork), news: news,
                pledge: app.pledge, marketplace: CatalogMarketplaceMetadata(isMarketplace: app.marketplaceID != nil)))
            guard app.containsIOSMetadata else { continue }
            for (index, release) in app.releases.enumerated() {
                releases.append(try ReleaseDescriptor(id: ReleaseID(UUID()), sourceAppID: id, sourceApplication: key,
                    track: release.track, version: release.version, build: release.build, platform: ReleasePlatformID("ios"),
                    descriptorDigest: release.descriptorDigest, catalogRevision: revision, artifactURL: release.downloadURL,
                    contentDigest: release.contentDigest, expectedByteCount: release.byteCount,
                    operatingSystems: release.operatingSystems, feedOrder: UInt32(index), publishedAt: release.date,
                    notes: release.notes))
            }
        }
        return try CatalogCorpus(revision: revision, schemaDigest: schema, applications: applications,
                                 releases: releases, validators: validators,
                                 authenticationHeritage: feed.authenticationHeritage, featuredApps: feed.featuredApps,
                                 metadata: .init(name: feed.name, subtitle: feed.subtitle, localizedDescription: feed.summary,
                                                 icon: feed.icon, header: feed.header, website: feed.website),
                                 news: feed.news)
    }
}

/// Shared route checks for anonymous source admission and refresh.
func validatedCatalogFeedRoute(requested: SourceURLIdentity, finalURL: URL, redirects: [SourceRedirectEvidence],
                               policy: FetchPolicy) throws -> SourceURLIdentity {
    let final = try SourceURLIdentity(normalizing: finalURL)
    var current = requested
    var visited = Set([requested.normalizedURL])
    guard redirects.count <= Int(policy.redirectLimit) else { throw sourceAdmissionFailure(.invalidInput, policy.context) }
    for hop in redirects {
        guard hop.from == current, [301, 302, 303, 307, 308].contains(hop.statusCode),
              hop.to.normalizerRevision == SourceURLIdentity.currentNormalizerRevision,
              hop.from.normalizerRevision == SourceURLIdentity.currentNormalizerRevision,
              hop.from.requestURL?.scheme != "https" || hop.to.requestURL?.scheme == "https",
              visited.insert(hop.to.normalizedURL).inserted else {
            throw sourceAdmissionFailure(.invalidInput, policy.context)
        }
        current = hop.to
    }
    guard current == final else { throw sourceAdmissionFailure(.invalidInput, policy.context) }
    return final
}

private actor SourceAdmissionAttempt {
    private var consumed = false

    func consume() -> Bool {
        guard !consumed, !Task.isCancelled else { return false }
        consumed = true
        return true
    }
}

private func sourceAdmissionFailure(_ code: FailureCode, _ context: CatalogRequestContext) -> Failure {
    let classification: FailureClassification
    switch code {
    case .cancelled, .deadlineExceeded:
        classification = .init(domain: .cancellation, code: code, phase: .validating, retry: .newAttempt,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .startNewAttempt)
    case .transportFailure:
        classification = .init(domain: .transport, code: code, phase: .acquiring, retry: .safeRead,
            effectCertainty: .unavailable, recoveryAction: .retrySafeRead)
    case .unknownOutcome:
        classification = .init(domain: .persistence, code: code, phase: .committing, retry: .afterReconciliation,
            effectCertainty: .unknown, recoveryAction: .reconcileEffect)
    default:
        classification = .init(domain: .application, code: code, phase: .validating, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none)
    }
    return Failure(classification: classification, operationID: context.operation.operationID,
                   attemptID: context.operation.attemptID, scope: context.scope)
}
