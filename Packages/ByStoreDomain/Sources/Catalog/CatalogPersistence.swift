import Foundation

/// Keys for the M09 owner's protected records. URLs stay in protected metadata.
@_spi(PrivateStore)
public enum CatalogOwnerKey: Hashable, Codable, Sendable {
    case registry(InstallationID)
    case source(SourceID)
    case application(SourceApplicationKey)
    case applicationIdentity(SourceAppID)
    case release(SourceReleaseKey)
    case releaseIdentity(ReleaseID)
    case selected(OperationIdentity)
    case cache(SourceID, ArtifactID, Scope, ContextGenerations)
}

@_spi(PrivateStore)
public struct CatalogRegistryEntry: Hashable, Sendable {
    public let sourceID: SourceID
    public let identities: SourceURLAliasSet
    public let finalIdentity: SourceURLIdentity

    public init(sourceID: SourceID, identities: SourceURLAliasSet, finalIdentity: SourceURLIdentity) {
        self.sourceID = sourceID
        self.identities = identities
        self.finalIdentity = finalIdentity
    }

    var claimedURLs: Set<NormalizedSourceURL> {
        Set([identities.current.normalizedURL, finalIdentity.normalizedURL]
            + identities.acceptedAliases.map(\.normalizedURL))
    }
}

@_spi(PrivateStore)
public struct CatalogRegistryRecord: Hashable, Sendable, CustomDebugStringConvertible {
    public let installationID: InstallationID
    public let entries: [CatalogRegistryEntry]
    public let discovery: SourceDiscoveryFeed?

    public init(installationID: InstallationID, entries: [CatalogRegistryEntry],
                discovery: SourceDiscoveryFeed? = nil) throws {
        let urls = entries.flatMap(\.claimedURLs)
        guard Set(entries.map(\.sourceID)).count == entries.count, Set(urls).count == urls.count else {
            throw catalogPersistenceFailure(.conflictingIdentity)
        }
        self.installationID = installationID
        self.entries = entries.sorted { $0.sourceID.rawValue.uuidString < $1.sourceID.rawValue.uuidString }
        self.discovery = discovery
    }

    public var debugDescription: String { "CatalogRegistryRecord(<redacted>)" }
}

/// A bounded, redacted observation from the validating catalog fetcher.
@_spi(PrivateStore)
public struct CatalogHTTPValidators: Hashable, Sendable, CustomStringConvertible {
    public let entityTag: String?
    public let lastModified: String?

    public init(entityTag: String? = nil, lastModified: String? = nil) throws {
        guard [entityTag, lastModified].compactMap({ $0 }).allSatisfy({
            (1...4_096).contains($0.utf8.count) && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }) else { throw catalogPersistenceFailure(.invalidInput) }
        self.entityTag = entityTag
        self.lastModified = lastModified
    }

    public var description: String { "CatalogHTTPValidators(<redacted>)" }
}

/// Display metadata admitted with the same revision as the source's catalog rows.
@_spi(PrivateStore)
public struct CatalogSourceMetadata: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let name: CatalogText
    public let subtitle: CatalogText?
    public let localizedDescription: CatalogText?
    public let icon: CatalogArtwork?
    public let header: CatalogArtwork?
    public let website: URL?

    public init(name: CatalogText, subtitle: CatalogText? = nil, localizedDescription: CatalogText? = nil,
                icon: CatalogArtwork? = nil, header: CatalogArtwork? = nil, website: URL? = nil) throws {
        if let website {
            guard website.baseURL == nil else { throw catalogPersistenceFailure(.invalidInput) }
            _ = try SourceURLIdentity(normalizing: website)
        }
        self.name = name
        self.subtitle = subtitle
        self.localizedDescription = localizedDescription
        self.icon = icon
        self.header = header
        self.website = website
    }

    public var description: String { "CatalogSourceMetadata(<redacted>)" }
    public var debugDescription: String { description }
}

@_spi(PrivateStore)
public struct CatalogSourceRecord: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let installationID: InstallationID
    public let id: SourceID
    public let originalURL: URL
    public let requested: SourceURLIdentity
    public let finalIdentity: SourceURLIdentity
    public let declaredGroup: SourceGroupID?
    public let trust: SourceTrustChoice
    public let decisionID: DecisionID
    public let schemaDigest: SHA256Digest
    public let generation: SourceGeneration
    public let revision: UInt64
    public let lastGood: CatalogRevision?
    public let applications: [SourceApplicationKey]
    public let releases: [SourceReleaseKey]
    public let validators: CatalogHTTPValidators?
    public let lastFailure: FailureClassification?
    public let tombstoned: Bool
    public let authenticationHeritage: CatalogSourceAuthenticationHeritage?
    /// Ordered, source-local featured identifiers. A missing list retains feed-order fallback.
    public let featuredApps: [OriginalBundleID]?
    public let metadata: CatalogSourceMetadata?
    /// Nil identifies an older row whose only available news may be attached to its apps.
    public let news: [CatalogSourceNews]?

    public init(
        installationID: InstallationID, id: SourceID, originalURL: URL,
        requested: SourceURLIdentity, finalIdentity: SourceURLIdentity,
        declaredGroup: SourceGroupID?, trust: SourceTrustChoice, decisionID: DecisionID, schemaDigest: SHA256Digest,
        generation: SourceGeneration, revision: UInt64, lastGood: CatalogRevision?,
        applications: [SourceApplicationKey] = [], releases: [SourceReleaseKey] = [],
        validators: CatalogHTTPValidators? = nil,
        lastFailure: FailureClassification? = nil, tombstoned: Bool = false,
        authenticationHeritage: CatalogSourceAuthenticationHeritage? = nil, featuredApps: [OriginalBundleID]? = nil,
        metadata: CatalogSourceMetadata? = nil, news: [CatalogSourceNews]? = nil
    ) throws {
        let originalIdentity = try SourceURLIdentity(normalizing: originalURL)
        let activeApplications = Set(applications)
        guard revision > 0, generation.rawValue > 0,
              originalIdentity == requested || requested.normalizerRevision > originalIdentity.normalizerRevision,
              applications.count < OwnerMutationPlan.maximumMutations,
              releases.count < OwnerMutationPlan.maximumMutations - applications.count,
              activeApplications.count == applications.count,
              Set(releases).count == releases.count,
              applications.allSatisfy({ $0.sourceID == id }),
              validFeaturedApps(featuredApps, in: applications),
              (featuredApps == nil && metadata == nil && news == nil) || (lastGood != nil && !tombstoned),
              validSourceNews(news),
              releases.allSatisfy({ activeApplications.contains($0.sourceApplication) }),
              lastGood.map({ $0.sourceID == id && $0.revision > 0 && $0.revision <= revision &&
                  ($0.sourceGeneration == generation || tombstoned) }) ?? true,
              (lastGood != nil || applications.isEmpty && releases.isEmpty),
              !tombstoned || applications.isEmpty && releases.isEmpty else { throw catalogPersistenceFailure(.invalidInput) }
        self.installationID = installationID
        self.id = id
        self.originalURL = originalURL
        self.requested = requested
        self.finalIdentity = finalIdentity
        self.declaredGroup = declaredGroup
        self.trust = trust
        self.decisionID = decisionID
        self.schemaDigest = schemaDigest
        self.generation = generation
        self.revision = revision
        self.lastGood = lastGood
        self.applications = applications
        self.releases = releases
        self.validators = validators
        self.lastFailure = lastFailure
        self.tombstoned = tombstoned
        self.authenticationHeritage = authenticationHeritage
        self.featuredApps = featuredApps
        self.metadata = metadata
        self.news = news
    }

    public var description: String { "CatalogSourceRecord(<redacted>)" }
    public var debugDescription: String { description }
}

/// A complete validated feed accepted together or left entirely unapplied.
@_spi(PrivateStore)
public struct CatalogCorpus: Sendable, CustomDebugStringConvertible {
    public let revision: CatalogRevision
    public let schemaDigest: SHA256Digest
    public let applications: [SourceApplication]
    public let releases: [ReleaseDescriptor]
    public let validators: CatalogHTTPValidators?
    public let authenticationHeritage: CatalogSourceAuthenticationHeritage?
    /// Ordered, source-local featured identifiers. A missing list retains feed-order fallback.
    public let featuredApps: [OriginalBundleID]?
    public let metadata: CatalogSourceMetadata?
    public let news: [CatalogSourceNews]?

    public init(revision: CatalogRevision, schemaDigest: SHA256Digest, applications: [SourceApplication],
                releases: [ReleaseDescriptor], validators: CatalogHTTPValidators? = nil,
                authenticationHeritage: CatalogSourceAuthenticationHeritage? = nil,
                featuredApps: [OriginalBundleID]? = nil, metadata: CatalogSourceMetadata? = nil,
                news: [CatalogSourceNews]? = nil) throws {
        guard applications.count < OwnerMutationPlan.maximumMutations,
              releases.count < OwnerMutationPlan.maximumMutations - applications.count,
              Set(applications.map(\.key)).count == applications.count,
              Set(applications.map(\.id)).count == applications.count,
              Set(releases.map(\.key)).count == releases.count,
              Set(releases.map(\.id)).count == releases.count,
              validFeaturedApps(featuredApps, in: applications.map(\.key)),
              validSourceNews(news),
              applications.allSatisfy({ $0.revision == revision }) else { throw catalogPersistenceFailure(.invalidInput) }
        let appIDs = Dictionary(uniqueKeysWithValues: applications.map { ($0.key, $0.id) })
        guard releases.allSatisfy({
            $0.catalogRevision == revision && appIDs[$0.key.sourceApplication] == $0.sourceAppID
        }) else { throw catalogPersistenceFailure(.conflictingIdentity) }
        self.revision = revision
        self.schemaDigest = schemaDigest
        self.applications = applications
        self.releases = releases
        self.validators = validators
        self.authenticationHeritage = authenticationHeritage
        self.featuredApps = featuredApps
        self.metadata = metadata
        self.news = news
    }

    public var debugDescription: String { "CatalogCorpus(<redacted>)" }
}

/// The M09 holder is distinct from the M08 physical file owner. This is a durable
/// reference to confirmed bytes and never restores the producing operation's lease.
@_spi(PrivateStore)
public struct CatalogCacheReference: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let sourceID: SourceID
    public let catalogRevision: CatalogRevision
    public let artifact: ArtifactRef
    public let file: ProtectedFileReference
    public let heldRelease: SourceReleaseKey?

    public init(sourceID: SourceID, catalogRevision: CatalogRevision, artifact: ArtifactRef,
                file: ProtectedFileReference, heldRelease: SourceReleaseKey? = nil) throws {
        guard catalogRevision.sourceID == sourceID,
              heldRelease.map({ $0.sourceApplication.sourceID == sourceID }) ?? true,
              file.owner == .artifacts, file.revision == 2, file.scope.sourceID == nil || file.scope.sourceID == sourceID,
              file.id == artifact.storageReferenceID, file.digest == artifact.id.digest.digest, file.byteCount == artifact.byteCount else {
            throw catalogPersistenceFailure(.staleGeneration)
        }
        self.sourceID = sourceID
        self.catalogRevision = catalogRevision
        self.artifact = artifact
        self.file = file
        self.heldRelease = heldRelease
    }

    public var description: String { "CatalogCacheReference(<redacted>)" }
    public var debugDescription: String { description }
}

@_spi(PrivateStore)
public enum CatalogOwnerRecord: Hashable, Sendable, CustomDebugStringConvertible {
    case registry(CatalogRegistryRecord)
    case source(CatalogSourceRecord)
    case application(SourceApplication)
    case applicationIdentity(SourceAppID, SourceApplicationKey)
    case release(ReleaseDescriptor)
    case releaseIdentity(ReleaseID, SourceReleaseKey)
    case selected(operation: OperationIdentity, release: ReleaseDescriptor)
    case cache(CatalogCacheReference)

    public var key: CatalogOwnerKey {
        switch self {
        case .registry(let value): .registry(value.installationID)
        case .source(let value): .source(value.id)
        case .application(let value): .application(value.key)
        case .applicationIdentity(let id, _): .applicationIdentity(id)
        case .release(let value): .release(value.key)
        case .releaseIdentity(let id, _): .releaseIdentity(id)
        case .selected(let operation, _): .selected(operation)
        case .cache(let value): .cache(value.sourceID, value.artifact.id, value.file.scope, value.file.generations)
        }
    }

    func validate(operation: OperationIdentity, scope: Scope, generations: ContextGenerations) throws {
        if case .cache(let value) = self {
            guard value.file.scope == scope, value.file.generations == generations else {
                throw catalogPersistenceFailure(.staleGeneration)
            }
        } else {
            guard scope == (try Scope(installationID: scope.installationID)), generations == ContextGenerations() else {
                throw catalogPersistenceFailure(.staleGeneration)
            }
        }
        switch self {
        case .registry(let value):
            guard value.installationID == scope.installationID else { throw catalogPersistenceFailure(.staleGeneration) }
        case .source(let value):
            guard value.installationID == scope.installationID else { throw catalogPersistenceFailure(.staleGeneration) }
        case .selected(let expected, _):
            guard operation == expected else { throw catalogPersistenceFailure(.staleGeneration) }
        default: break
        }
    }

    public var debugDescription: String { "CatalogOwnerRecord(<redacted>)" }
}

private func validFeaturedApps(_ featured: [OriginalBundleID]?, in applications: [SourceApplicationKey]) -> Bool {
    guard let featured else { return true }
    guard featured.count <= applications.count else { return false }
    let ids = Set(featured)
    return ids.count == featured.count && ids.isSubset(of: Set(applications.map(\.originalBundleID)))
}

private func validSourceNews(_ news: [CatalogSourceNews]?) -> Bool {
    guard let news else { return true }
    return news.count <= SourceApplication.maximumNewsItems && Set(news.map(\.item.identifier)).count == news.count
}

private func catalogPersistenceFailure(_ code: FailureCode) -> Failure {
    Failure(classification: .init(domain: .persistence, code: code, phase: .committing,
                                  retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
}
