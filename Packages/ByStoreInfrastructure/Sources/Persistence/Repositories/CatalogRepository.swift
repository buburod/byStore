@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// M09 supplies the validated catalog. M17 owns sqlite admission, record revisions and the
/// commit ledger. A file remains M08-owned even when a distinct M09 record holds it.
public actor CatalogRepository: SourceDiscoveryStore {
    private let store: PrivateStore
    private let schema: StoreSchema
    private let installation: Scope
    private let artifacts: ArtifactsRepository
    private let clock: any MonotonicClock
    private let generations: (any ConfigurationGenerationFence)?

    public init(store: PrivateStore, schema: StoreSchema, installationID: InstallationID,
                artifacts: ArtifactsRepository, clock: any MonotonicClock = ProtectedFileSystemClock(),
                generations: (any ConfigurationGenerationFence)? = nil) throws {
        guard artifacts.belongs(to: store), schema.version >= PrivateStore.catalogWriterSchemaVersion else {
            throw catalogFailure(.unavailable)
        }
        self.store = store
        self.schema = schema
        self.installation = try Scope(installationID: installationID)
        self.artifacts = artifacts
        self.clock = clock
        self.generations = generations
    }

    public func revision(deadline: MonotonicDeadline) async throws -> StoreRevision {
        try check(deadline)
        let revision = try await store.revision(for: installation, generations: ContextGenerations())
        try check(deadline)
        return revision
    }

    public func discoverySnapshot(for scope: Scope, before deadline: MonotonicDeadline) async throws
        -> SourceDiscoverySnapshot {
        guard scope == installation else { throw catalogFailure(.staleGeneration) }
        let expected = try await revision(deadline: deadline)
        let feed = try await registry().discovery
        guard try await revision(deadline: deadline) == expected else { throw catalogFailure(.staleGeneration) }
        return SourceDiscoverySnapshot(revision: expected, feed: feed)
    }

    /// Read the same registry used by admission, bound to one current installation revision.
    @_spi(PrivateStore)
    public func sourceAdmissionSnapshot(context: CatalogRequestContext) async throws
        -> (revision: StoreRevision, registry: CatalogRegistryRecord) {
        guard context.scope.appID == nil else { throw catalogFailure(.staleGeneration, context) }
        try await check(context, source: nil)
        let expected = try await revision(deadline: context.deadline)
        let value = try await registry()
        try await check(context, source: nil)
        guard try await revision(deadline: context.deadline) == expected else {
            throw catalogFailure(.staleGeneration, context)
        }
        return (expected, value)
    }

    public func commitDiscovery(_ feed: SourceDiscoveryFeed, replacing expected: StoreRevision,
                                context: CatalogRequestContext, batchID: UUID) async throws -> CommitReceipt {
        guard context.scope == installation, context.generations == ContextGenerations() else {
            throw catalogFailure(.staleGeneration, context)
        }
        try await check(context, source: nil)
        let observed = try await begin(expected, context)
        let current = try await registry()
        let replacement = try CatalogRegistryRecord(installationID: installation.installationID,
            entries: current.entries, discovery: feed)
        return try await commit([.upsert(record(.registry(replacement)))], expected: expected,
                                observed: observed, context: context, batchID: batchID)
    }

    /// M09 cache records share the original M08 physical inventory on this writer.
    @_spi(PrivateStore)
    public func startupRecoveryRegistration(before deadline: MonotonicDeadline) async throws
        -> (registration: RecoveryOwnerAuthorityRegistration, revision: StoreRevision) {
        let revision = try await startupRecoveryRevision(before: deadline)
        let registration = try await artifacts.recoveryRegistration(at: revision, before: deadline)
        try check(deadline)
        return (registration, revision)
    }

    @_spi(PrivateStore)
    public func startupRecoveryRevision(before deadline: MonotonicDeadline) async throws -> StoreRevision {
        try check(deadline)
        let revision = try await store.recoveryStoreRevision(schema: schema)
        try check(deadline)
        guard revision.scope == installation else { throw catalogFailure(.staleGeneration) }
        return revision
    }

    @_spi(PrivateStore)
    public func source(_ id: SourceID, deadline: MonotonicDeadline) async throws -> CatalogSourceRecord? {
        try check(deadline)
        let source = try await storedSource(id)
        try check(deadline)
        return source
    }

    /// The detail header and ordered app rows come from one committed catalog observation.
    @_spi(PrivateStore)
    public func sourceDetails(_ context: CatalogRequestContext) async throws
        -> (source: CatalogSourceRecord, applications: [SourceApplication]) {
        guard let id = context.scope.sourceID, context.scope.appID == nil else {
            throw catalogFailure(.staleGeneration, context)
        }
        try await check(context, source: id)
        let observed = try await store.recoveryStoreRevision(schema: schema)
        let source = try await activeSource(id, context)
        let applications = try await storedApplications(source, context: context)
        try await finishRead(observed, context, source: id, generation: source.generation)
        return (source, applications)
    }

    /// Read source-level news and the app rows needed to interpret an older source record.
    @_spi(PrivateStore)
    public func newsSource(_ id: SourceID, context: CatalogRequestContext) async throws
        -> (source: CatalogSourceRecord, legacyApplications: [SourceApplication])? {
        guard context.scope.appID == nil else { throw catalogFailure(.staleGeneration, context) }
        try await check(context, source: id, allowUnassignedSource: true)
        let observed = try await store.recoveryStoreRevision(schema: schema)
        let source = try await storedSource(id)
        if let source, context.scope.sourceID != nil, source.generation != context.sourceGeneration {
            throw catalogFailure(.staleGeneration, context)
        }
        let legacy: [SourceApplication]
        if let source, !source.tombstoned, source.trust != .blocked, source.news == nil {
            legacy = try await storedApplications(source, context: context)
        } else {
            legacy = []
        }
        try await finishRead(observed, context, source: context.scope.sourceID, generation: context.sourceGeneration)
        return source.map { ($0, legacy) }
    }

    private func storedApplications(_ source: CatalogSourceRecord, context: CatalogRequestContext) async throws -> [SourceApplication] {
        var applications: [SourceApplication] = []
        applications.reserveCapacity(source.applications.count)
        for key in source.applications {
            try check(context.deadline)
            guard case .application(let app)? = try await stored(.application(key)), app.revision == source.lastGood else {
                throw catalogFailure(.integrityFailure, context)
            }
            applications.append(app)
        }
        return applications
    }

    @_spi(PrivateStore)
    public func add(_ id: SourceID, originalURL: URL, candidate: SourceCandidate, consent: SourceConsent,
                    expected: StoreRevision, batchID: UUID, initialCorpus: CatalogCorpus? = nil) async throws -> CommitReceipt {
        let context = candidate.context
        try await check(context, source: id, allowUnassignedSource: true)
        guard try SourceURLIdentity(normalizing: originalURL) == candidate.requestIdentity else {
            throw catalogFailure(.conflictingIdentity, context)
        }
        let observed = try await begin(expected, context)
        let registry = try await registry()
        guard registry.discovery?.blocks(candidate) != true else { throw catalogFailure(.userRejected, context) }
        let previous = try await storedSource(id)
        let aliases: SourceURLAliasSet
        if let previous {
            guard previous.tombstoned, previous.generation == context.sourceGeneration,
                  previous.decisionID != consent.decisionID,
                  let original = registry.entries.first(where: { $0.sourceID == id }),
                  original.identities.current == candidate.requestIdentity,
                  original.finalIdentity == candidate.finalIdentity else {
                throw catalogFailure(.conflictingIdentity, context)
            }
            aliases = original.identities
        } else {
            guard !registry.entries.contains(where: { $0.sourceID == id }) else {
                throw catalogFailure(.integrityFailure, context)
            }
            aliases = try SourceURLAliasSet(current: candidate.requestIdentity)
        }
        let entry = CatalogRegistryEntry(sourceID: id, identities: aliases, finalIdentity: candidate.finalIdentity)
        let nextRegistry = try updating(registry, with: entry)
        let nextRevision = try successor(previous?.revision ?? 0, context)
        var changes: [OwnerStoreMutation] = [.upsert(record(.registry(nextRegistry)))]
        if let corpus = initialCorpus {
            guard corpus.revision.sourceID == id, corpus.revision.sourceGeneration == context.sourceGeneration,
                  corpus.revision.revision == nextRevision, corpus.revision.corpusDigest == candidate.revision,
                  corpus.schemaDigest == candidate.schemaDigest else {
                throw catalogFailure(.conflictingIdentity, context)
            }
            changes += try await corpusMutations(corpus, context: context)
        }
        let next = try CatalogSourceRecord(installationID: installation.installationID, id: id,
            originalURL: originalURL, requested: candidate.requestIdentity, finalIdentity: candidate.finalIdentity,
            declaredGroup: candidate.declaredGroupID, trust: consent.trustChoice, decisionID: consent.decisionID,
            schemaDigest: candidate.schemaDigest, generation: context.sourceGeneration,
            revision: nextRevision, lastGood: initialCorpus?.revision,
            applications: initialCorpus?.applications.map(\.key) ?? [], releases: initialCorpus?.releases.map(\.key) ?? [],
            validators: initialCorpus?.validators, authenticationHeritage: initialCorpus?.authenticationHeritage,
            featuredApps: initialCorpus?.featuredApps, metadata: initialCorpus?.metadata, news: initialCorpus?.news)
        changes.append(.upsert(record(.source(next))))
        try await check(context, source: id, allowUnassignedSource: true)
        try consent.validate(for: candidate, currentScope: context.scope, currentGenerations: context.generations,
            currentSourceGeneration: previous?.generation ?? context.sourceGeneration, at: clock.now())
        return try await commit(changes, expected: expected, observed: observed, context: context,
                                batchID: batchID, deadline: consent.expiresAt)
    }

    /// Read one source and the current registry at the same protected revision.
    @_spi(PrivateStore)
    public func refreshBaseline(_ policy: FetchPolicy) async throws
        -> (source: CatalogSourceRecord, registry: CatalogRegistryRecord, revision: StoreRevision) {
        let context = policy.context
        guard let id = context.scope.sourceID, context.scope.appID == nil else {
            throw catalogFailure(.staleGeneration, context)
        }
        try await check(context, source: id)
        try policy.validate(sourceID: id, at: clock.now())
        let observed = try await store.recoveryStoreRevision(schema: schema)
        let revision = try await self.revision(deadline: context.deadline)
        let source = try await activeSource(id, context)
        guard source.revision == policy.expectedRevision else { throw catalogFailure(.staleGeneration, context) }
        let registry = try await registry()
        guard let entry = registry.entries.first(where: { $0.sourceID == id }),
              entry.identities.current == source.requested, entry.finalIdentity == source.finalIdentity else {
            throw catalogFailure(.integrityFailure, context)
        }
        try await finishRead(observed, context, source: id, generation: source.generation)
        return (source, registry, revision)
    }

    /// Keep persisted identities for matching natural keys, including rows retired from visibility.
    @_spi(PrivateStore)
    public func mergeRefresh(_ incoming: CatalogCorpus, policy: FetchPolicy, expected: StoreRevision,
                             batchID: UUID) async throws -> CommitReceipt {
        let context = policy.context
        let sourceID = incoming.revision.sourceID
        try policy.validate(sourceID: sourceID, at: clock.now())
        let baseline = try await refreshBaseline(policy)
        guard baseline.revision == expected else { throw catalogFailure(.staleGeneration, context) }

        var applications: [SourceApplication] = []
        for app in incoming.applications {
            try check(context.deadline)
            let id = try await priorApplication(app.key, context: context)?.id ?? app.id
            applications.append(try SourceApplication(id: id, key: app.key, revision: app.revision,
                name: app.name, developer: app.developer, subtitle: app.subtitle,
                localizedDescription: app.localizedDescription, category: app.category, icon: app.icon,
                websiteURL: app.websiteURL, permissions: app.permissions, screenshots: app.screenshots,
                news: app.news, operatingSystems: app.operatingSystems, pledge: app.pledge, marketplace: app.marketplace))
        }
        let appIDs = Dictionary(uniqueKeysWithValues: applications.map { ($0.key, $0.id) })
        var releases: [ReleaseDescriptor] = []
        for release in incoming.releases {
            try check(context.deadline)
            guard let appID = appIDs[release.key.sourceApplication] else { throw catalogFailure(.conflictingIdentity, context) }
            let id: ReleaseID
            if let record = try await stored(.release(release.key)) {
                guard case .release(let prior) = record else { throw catalogFailure(.integrityFailure, context) }
                id = prior.id
            } else {
                id = release.id
            }
            releases.append(try ReleaseDescriptor(id: id, sourceAppID: appID, sourceApplication: release.key.sourceApplication,
                track: release.key.trackID, version: release.key.version, build: release.key.build, platform: release.key.platform,
                descriptorDigest: release.key.artifactDescriptorDigest, catalogRevision: release.catalogRevision,
                artifactURL: release.artifactURL, contentDigest: release.contentDigest, expectedByteCount: release.expectedByteCount,
                operatingSystems: release.operatingSystems, feedOrder: release.feedOrder,
                publishedAt: release.publishedAt, notes: release.notes))
        }
        let corpus = try CatalogCorpus(revision: incoming.revision, schemaDigest: incoming.schemaDigest,
            applications: applications, releases: releases, validators: incoming.validators,
            authenticationHeritage: incoming.authenticationHeritage, featuredApps: incoming.featuredApps,
            metadata: incoming.metadata, news: incoming.news)
        return try await merge(corpus, policy: policy, expected: expected, batchID: batchID)
    }

    /// A matching HTTP 304 can clear stale state without rewriting the validated corpus.
    @_spi(PrivateStore)
    public func confirmNotModified(_ retained: CatalogRevision, validators: CatalogHTTPValidators,
                                   policy: FetchPolicy, expected: StoreRevision, batchID: UUID) async throws -> CommitReceipt? {
        let context = policy.context
        let id = retained.sourceID
        try await check(context, source: id)
        try policy.validate(sourceID: id, at: clock.now())
        let observed = try await begin(expected, context)
        let source = try await activeSource(id, context)
        guard !policy.responseCachingDisabled, source.revision == policy.expectedRevision,
              source.lastGood == retained, source.requested == source.finalIdentity,
              source.validators == validators, validators.entityTag != nil || validators.lastModified != nil else {
            throw catalogFailure(.staleGeneration, context)
        }
        let registry = try await registry()
        guard registry.discovery?.blocks(source.requested) != true else { throw catalogFailure(.userRejected, context) }
        guard source.lastFailure != nil else {
            try await finishRead(observed, context, source: id, generation: source.generation)
            return nil
        }
        let updated = try revise(source, context: context, lastFailure: nil)
        return try await commit([.upsert(record(.source(updated)))], expected: expected, observed: observed,
            context: context, batchID: batchID)
    }

    /// The caller has validated the complete candidate feed against the accepted source.
    /// A failed fetch has its own observation path and never supplies an empty corpus here.
    @_spi(PrivateStore)
    public func merge(_ corpus: CatalogCorpus, policy: FetchPolicy, expected: StoreRevision,
                      batchID: UUID) async throws -> CommitReceipt {
        let id = corpus.revision.sourceID
        let context = policy.context
        try await check(context, source: id)
        try policy.validate(sourceID: id, at: clock.now())
        let observed = try await begin(expected, context)
        let prior = try await activeSource(id, context)
        guard prior.revision == policy.expectedRevision,
              corpus.revision.revision == (try successor(prior.revision, context)),
              corpus.revision.sourceGeneration == prior.generation else { throw catalogFailure(.staleGeneration, context) }
        var changes = try await corpusMutations(corpus, context: context)
        let updated = try CatalogSourceRecord(installationID: prior.installationID, id: id,
            originalURL: prior.originalURL, requested: prior.requested, finalIdentity: prior.finalIdentity,
            declaredGroup: prior.declaredGroup, trust: prior.trust, decisionID: prior.decisionID,
            schemaDigest: corpus.schemaDigest, generation: prior.generation, revision: corpus.revision.revision,
            lastGood: corpus.revision, applications: corpus.applications.map(\.key), releases: corpus.releases.map(\.key),
            validators: policy.responseCachingDisabled ? nil : corpus.validators,
            authenticationHeritage: corpus.authenticationHeritage, featuredApps: corpus.featuredApps,
            metadata: corpus.metadata, news: corpus.news)
        changes.append(.upsert(record(.source(updated))))
        try await check(context, source: id, current: prior.generation)
        return try await commit(changes, expected: expected, observed: observed, context: context, batchID: batchID)
    }

    @_spi(PrivateStore)
    public func recordFailure(_ failure: FailureClassification, policy: FetchPolicy, expected: StoreRevision,
                              batchID: UUID) async throws -> CommitReceipt {
        let context = policy.context
        guard let id = context.scope.sourceID else { throw catalogFailure(.staleGeneration, context) }
        try await check(context, source: id)
        let observed = try await begin(expected, context)
        let prior = try await activeSource(id, context)
        guard prior.revision == policy.expectedRevision else { throw catalogFailure(.staleGeneration, context) }
        let updated = try revise(prior, context: context, lastFailure: failure)
        return try await commit([.upsert(record(.source(updated)))], expected: expected, observed: observed,
            context: context, batchID: batchID)
    }

    /// Only the registered original URL is renormalized. The old identity remains reserved,
    /// and a collision aborts the same catalog CAS that would update the canonical identity.
    @_spi(PrivateStore)
    public func migrateURL(_ id: SourceID, context: CatalogRequestContext, expectedSourceRevision: UInt64,
                           expected: StoreRevision, batchID: UUID) async throws -> CommitReceipt? {
        try await check(context, source: id)
        let observed = try await begin(expected, context)
        let source = try await activeSource(id, context)
        guard source.revision == expectedSourceRevision else { throw catalogFailure(.staleGeneration, context) }
        let registry = try await registry()
        guard let entry = registry.entries.first(where: { $0.sourceID == id }),
              entry.identities.current == source.requested, entry.finalIdentity == source.finalIdentity else {
            throw catalogFailure(.integrityFailure, context)
        }
        let current = try SourceURLIdentity(normalizing: source.originalURL)
        if current == entry.identities.current {
            try await finishRead(observed, context, source: id, generation: source.generation)
            return nil
        }
        let identities = try entry.identities.migrating(to: current)
        let next = try updating(registry, with: CatalogRegistryEntry(sourceID: id, identities: identities,
                                                                    finalIdentity: source.finalIdentity))
        let updated = try revise(source, context: context, requested: current, lastFailure: source.lastFailure)
        return try await commit([.upsert(record(.registry(next))), .upsert(record(.source(updated)))],
            expected: expected, observed: observed, context: context, batchID: batchID)
    }

    /// Observe the exact source at one M17 revision before asking for its removal.
    @_spi(PrivateStore)
    public func removalBaseline(_ id: SourceID, context: CatalogRequestContext) async throws
        -> (source: CatalogSourceRecord, revision: StoreRevision) {
        try await checkRemovalScope(id, context)
        let observed = try await store.recoveryStoreRevision(schema: schema)
        let revision = try await self.revision(deadline: context.deadline)
        let source = try await removableSource(id, context: context)
        try await finishRead(observed, context, source: id, generation: source.generation)
        return (source, revision)
    }

    /// Scope removal to the same committed revision as the installed and cache references.
    @_spi(PrivateStore)
    public func removalInventory(_ id: SourceID, context: CatalogRequestContext) async throws ->
        (source: CatalogSourceRecord, revision: StoreRevision, inventoryRevision: StoreRevision,
         installed: [InstalledApplicationRecord], caches: [CatalogCacheReference]) {
        try await checkRemovalScope(id, context)
        let observed = try await store.recoveryStoreRevision(schema: schema)
        let revision = try await self.revision(deadline: context.deadline)
        let source = try await removableSource(id, context: context)
        let references = try await store.catalogRemovalReferences(source: id, at: observed, schema: schema)
        try await finishRead(observed, context, source: id, generation: source.generation)
        return (source, revision, observed, references.installed, references.caches)
    }

    /// Retire the existing cache hold under the original reference's scope and generation.
    @_spi(PrivateStore)
    public func retireCacheAfterRemoval(_ reference: CatalogCacheReference, context: CatalogRequestContext) async throws -> Bool {
        try await checkRemovalScope(reference.sourceID, context)
        let file = reference.file
        let saved = CatalogRequestContext(operation: context.operation, scope: file.scope, generations: file.generations,
            sourceGeneration: context.sourceGeneration, deadline: context.deadline)
        let expected = try await store.revision(for: file.scope, generations: file.generations)
        let receipt = try await releaseCacheIfUnleased(reference, context: saved, expected: expected, batchID: UUID())
        if case .unknown(let failure)? = receipt?.disposition { throw failure }
        return receipt != nil
    }

    /// The catalog tombstone retains the exact URL reservation and last-good release history.
    /// The transaction touches only the catalog's own source row.
    public func remove(_ id: SourceID, context: CatalogRequestContext, expectedSourceRevision: UInt64,
                       expected: StoreRevision, batchID: UUID, inventoryRevision: StoreRevision? = nil) async throws -> CommitReceipt {
        try await checkRemovalScope(id, context)
        let observed = try await begin(expected, context)
        guard inventoryRevision == nil || inventoryRevision == observed else { throw catalogFailure(.staleGeneration, context) }
        let source = try await removableSource(id, context: context)
        guard source.revision == expectedSourceRevision else { throw catalogFailure(.staleGeneration, context) }
        let tombstone = try revise(source, context: context, tombstone: true, lastFailure: source.lastFailure)
        return try await commit([.upsert(record(.source(tombstone)))],
            expected: expected, observed: observed, context: context, batchID: batchID)
    }

    /// Reopen the original M17 ledger using the exact tombstone, source generation and operation.
    /// A time limit for the read does not alter the original dispatch identity.
    @_spi(PrivateStore)
    public func reconcileRemoval(_ id: SourceID, context: CatalogRequestContext, expectedSourceRevision: UInt64,
                                 expected: StoreRevision, batchID: UUID) async throws -> CommitReceipt? {
        try await checkRemovalScope(id, context)
        try expected.validate(schema: schema, scope: installation, generations: .init())
        let sourceRevision = try successor(expectedSourceRevision, context)
        let generation = try successor(context.sourceGeneration.rawValue, context)
        guard let source = try await storedSource(id), source.tombstoned, source.revision == sourceRevision,
              source.generation.rawValue == generation else { return nil }
        let plan = try OwnerMutationPlan(id: batchID, owner: .catalog, operation: context.operation,
            scope: expected.scope, generations: expected.generations, deadline: context.deadline,
            mutations: [.upsert(record(.source(source)))])
        let receipt = try await store.reconcileCatalogOwnerMutation(plan, expected: expected, schema: schema)
        try await checkRemovalScope(id, context)
        return receipt
    }

    private func checkRemovalScope(_ id: SourceID, _ context: CatalogRequestContext) async throws {
        guard context.scope.appID == nil else { throw catalogFailure(.staleGeneration, context) }
        try await check(context, source: id)
    }

    private func removableSource(_ id: SourceID, context: CatalogRequestContext) async throws -> CatalogSourceRecord {
        guard let source = try await storedSource(id), !source.tombstoned else {
            throw catalogFailure(.unavailable, context)
        }
        guard source.generation == context.sourceGeneration else { throw catalogFailure(.staleGeneration, context) }
        let registry = try await registry()
        guard let entry = registry.entries.first(where: { $0.sourceID == id }),
              entry.identities.current == source.requested, entry.finalIdentity == source.finalIdentity else {
            throw catalogFailure(.integrityFailure, context)
        }
        return source
    }

    public func application(_ key: SourceApplicationKey, context: CatalogRequestContext) async throws -> SourceApplication? {
        try await check(context, source: key.sourceID)
        guard context.scope.appID == nil || context.scope.appID == .catalog(key) else {
            throw catalogFailure(.staleGeneration, context)
        }
        let observed = try await store.recoveryStoreRevision(schema: schema)
        let source = try await activeSource(key.sourceID, context)
        let app: SourceApplication?
        if source.applications.contains(key) {
            guard case .application(let current)? = try await stored(.application(key)), current.revision == source.lastGood else {
                throw catalogFailure(.integrityFailure, context)
            }
            app = current
        } else {
            app = nil
        }
        try await finishRead(observed, context, source: source.id, generation: source.generation)
        return app
    }

    public func releases(_ query: ReleaseQuery) async throws -> [ReleaseDescriptor] {
        let releases = try await readReleases(query, compatibleOnly: true)
        return Array(releases.sorted(by: ReleaseDescriptor.precedesInFeed).prefix(Int(query.limit)))
    }

    /// The bounded corpus supplies incompatible releases for version history and fallback display.
    /// The presentation applies the query's display limit after finding the latest compatible row.
    @_spi(PrivateStore)
    public func releaseHistory(_ query: ReleaseQuery) async throws -> [ReleaseDescriptor] {
        try await readReleases(query, compatibleOnly: false)
    }

    private func readReleases(_ query: ReleaseQuery, compatibleOnly: Bool) async throws -> [ReleaseDescriptor] {
        let id = query.sourceApplication.sourceID
        let context = query.context
        try await check(context, source: id)
        let observed = try await store.recoveryStoreRevision(schema: schema)
        let source = try await activeSource(id, context)
        guard source.lastGood == query.catalogRevision else { throw catalogFailure(.staleGeneration, context) }
        var result: [ReleaseDescriptor] = []
        for key in source.releases where key.sourceApplication == query.sourceApplication && key.platform == query.platform {
            try check(context.deadline)
            guard query.channel == nil || key.trackID == query.channel else { continue }
            guard case .release(let release)? = try await stored(.release(key)), release.catalogRevision == source.lastGood else {
                throw catalogFailure(.integrityFailure, context)
            }
            if !compatibleOnly || release.operatingSystems.contains(query.targetOS) { result.append(release) }
        }
        try await finishRead(observed, context, source: id, generation: source.generation)
        return result
    }

    /// Freeze a selection by operation and attempt before handing it to acquisition.
    /// Reopened selections are historical descriptors, without acquisition authority.
    public func select(_ id: ReleaseID, target: TargetCompatibility, expected: StoreRevision,
                       batchID: UUID) async throws -> AcquisitionSpec {
        let context = target.context
        let sourceID = target.sourceApplication.sourceID
        try await check(context, source: sourceID)
        let observed = try await begin(expected, context)
        let source = try await activeSource(sourceID, context)
        guard source.trust == .metadataAndReleaseSelection else { throw catalogFailure(.userRejected, context) }
        guard source.lastGood == target.catalogRevision else { throw catalogFailure(.staleGeneration, context) }
        guard case .releaseIdentity(let binding, let key)? = try await stored(.releaseIdentity(id)), binding == id,
              source.releases.contains(key), key.sourceApplication == target.sourceApplication,
              case .release(let release)? = try await stored(.release(key)), release.id == id else {
            throw catalogFailure(.unavailable, context)
        }
        let immediate = try release.select(for: target, at: clock.now())
        let selected = CatalogOwnerRecord.selected(operation: context.operation, release: release)
        if let prior = try await stored(selected.key) {
            guard prior == selected else { throw catalogFailure(.conflictingIdentity, context) }
            try await finishRead(observed, context, source: sourceID, generation: source.generation)
            return immediate
        }
        let result = try await commit([.upsert(record(selected))], expected: expected, observed: observed,
            context: context, batchID: batchID)
        if case .unknown(let failure) = result.disposition { throw failure }
        do {
            let current = try await activeSource(sourceID, context)
            try await check(context, source: sourceID, current: current.generation)
        } catch {
            // The selection was committed. A failed final check stops acquisition and preserves recovery.
            let classification = FailureClassification(domain: .persistence, code: .persistenceFailure,
                phase: .committing, retry: .afterReconciliation, effectCertainty: .confirmed, recoveryAction: .reconcileEffect)
            let failure = Failure.normalized(error, as: classification)
            throw Failure(classification: .init(domain: failure.domain, code: failure.code, phase: .committing,
                retry: .afterReconciliation, effectCertainty: .confirmed, recoveryAction: .reconcileEffect),
                operationID: context.operation.operationID, attemptID: context.operation.attemptID,
                scope: context.scope, backendCode: failure.backendCode)
        }
        return immediate
    }

    public func historicalSelection(operation: OperationIdentity, deadline: MonotonicDeadline) async throws -> ReleaseDescriptor? {
        try check(deadline)
        let selected = try await stored(.selected(operation))
        try check(deadline)
        guard case .selected(let prior, let release)? = selected, prior == operation else { return nil }
        return release
    }

    /// Register a hold for an already committed and verified M08 original, including
    /// the exact file identity and accepted source/corpus revision.
    @_spi(PrivateStore)
    public func holdCache(original: OriginalPayloadRequest, revision: CatalogRevision, heldRelease: SourceReleaseKey?,
                          context: CatalogRequestContext, expected: StoreRevision, batchID: UUID) async throws -> CommitReceipt {
        let id = revision.sourceID
        try await check(context, source: id)
        guard original.operation == context.operation, original.scope == context.scope,
              original.generations == context.generations, original.deadline.instant <= context.deadline.instant else {
            throw catalogFailure(.staleGeneration, context)
        }
        let observed = try await begin(expected, context, physicalScope: original.scope)
        let source = try await activeSource(id, context)
        guard source.lastGood == revision, heldRelease.map(source.releases.contains) ?? true else {
            throw catalogFailure(.staleGeneration, context)
        }
        guard let lease = try await artifacts.retainOriginal(original), case .file(let file) = lease.resource.reference else {
            throw catalogFailure(.unavailable, context)
        }
        do {
            try lease.validate(for: original, at: clock.now())
            let reference = try CatalogCacheReference(sourceID: id, catalogRevision: revision, artifact: lease.lease.artifact,
                                                       file: file, heldRelease: heldRelease)
            let result = try await commit([.upsert(record(.cache(reference)))], expected: expected, observed: observed,
                context: context, batchID: batchID, deadline: lease.lease.deadline, reference: reference)
            await artifacts.releaseOriginal(lease)
            return result
        } catch {
            await artifacts.releaseOriginal(lease)
            throw error
        }
    }

    /// Only withdraw the original M09 hold after its corpus is superseded or retired.
    /// M17 independently refuses withdrawal while an exact journal hold exists.
    @_spi(PrivateStore)
    public func releaseCache(_ reference: CatalogCacheReference, context: CatalogRequestContext,
                             expected: StoreRevision, batchID: UUID) async throws -> CommitReceipt {
        guard let receipt = try await releaseCacheIfUnleased(reference, context: context, expected: expected, batchID: batchID)
        else { throw catalogFailure(.userRejected, context) }
        return receipt
    }

    /// A nil result preserves a known M08 borrower. The M17 transaction also checks physical
    /// leases and durable journal holds before it can remove the catalog reference.
    @_spi(PrivateStore)
    public func releaseCacheIfUnleased(_ reference: CatalogCacheReference, context: CatalogRequestContext,
                                      expected: StoreRevision, batchID: UUID) async throws -> CommitReceipt? {
        let id = reference.sourceID
        try await check(context, source: id)
        guard reference.file.scope == context.scope, reference.file.generations == context.generations else {
            throw catalogFailure(.staleGeneration, context)
        }
        let observed = try await begin(expected, context, physicalScope: reference.file.scope)
        guard let source = try await storedSource(id), source.generation == context.sourceGeneration,
              source.tombstoned || source.lastGood != reference.catalogRevision else {
            throw catalogFailure(.userRejected, context)
        }
        let key = record(.cache(reference)).key
        guard let prior = try await read(key, scope: reference.file.scope, generations: reference.file.generations),
              prior.historicalRecord == record(.cache(reference)) else { throw catalogFailure(.staleGeneration, context) }
        return try await artifacts.withUnleasedFile(reference.file, deadline: context.deadline) {
            try await self.commit([.remove(key, expectedRecordRevision: prior.recordRevision)], expected: expected,
                observed: observed, context: context, batchID: batchID, reference: reference, releasingCache: true)
        }
    }

    private func corpusMutations(_ corpus: CatalogCorpus, context: CatalogRequestContext) async throws -> [OwnerStoreMutation] {
        var changes: [OwnerStoreMutation] = []
        for app in corpus.applications {
            try check(context.deadline)
            try await validateApplication(app, context: context)
            if let binding = try await stored(.applicationIdentity(app.id)) {
                guard binding == .applicationIdentity(app.id, app.key) else {
                    throw catalogFailure(.conflictingIdentity, context)
                }
            } else {
                changes.append(.upsert(record(.applicationIdentity(app.id, app.key))))
            }
            changes.append(.upsert(record(.application(app))))
        }
        for release in corpus.releases {
            try check(context.deadline)
            if let existing = try await stored(.release(release.key)) {
                guard case .release(let old) = existing, sameRelease(old, release) else {
                    throw catalogFailure(.conflictingIdentity, context)
                }
            }
            if let binding = try await stored(.releaseIdentity(release.id)) {
                guard binding == .releaseIdentity(release.id, release.key) else {
                    throw catalogFailure(.conflictingIdentity, context)
                }
            } else {
                changes.append(.upsert(record(.releaseIdentity(release.id, release.key))))
            }
            changes.append(.upsert(record(.release(release))))
        }
        return changes
    }

    private func validateApplication(_ app: SourceApplication, context: CatalogRequestContext) async throws {
        if let prior = try await priorApplication(app.key, context: context), prior.id != app.id {
            throw catalogFailure(.conflictingIdentity, context)
        }
    }

    private func priorApplication(_ key: SourceApplicationKey, context: CatalogRequestContext) async throws -> SourceApplication? {
        if let row = try await stored(.application(key)) {
            guard case .application(let prior) = row else { throw catalogFailure(.integrityFailure, context) }
            return prior
        }
        // V1 knew only app metadata. It could not prove an original URL or a file hold.
        let scope = try Scope(installationID: installation.installationID, sourceID: key.sourceID)
        guard let legacy = try await read(.catalogApplication(key), scope: scope, generations: ContextGenerations()) else {
            return nil
        }
        guard case .catalogApplication(let prior) = legacy.historicalRecord, prior.key == key else {
            throw catalogFailure(.integrityFailure, context)
        }
        return prior
    }

    private func sameRelease(_ a: ReleaseDescriptor, _ b: ReleaseDescriptor) -> Bool {
        a.id == b.id && a.sourceAppID == b.sourceAppID && a.key == b.key &&
            a.artifactURL == b.artifactURL && a.contentDigest == b.contentDigest &&
            a.expectedByteCount == b.expectedByteCount && a.operatingSystems == b.operatingSystems &&
            a.publishedAt == b.publishedAt
    }

    private func successor(_ revision: UInt64, _ context: CatalogRequestContext) throws -> UInt64 {
        let (next, overflow) = revision.addingReportingOverflow(1)
        guard !overflow else { throw catalogFailure(.invariantViolation, context) }
        return next
    }

    private func revise(_ source: CatalogSourceRecord, context: CatalogRequestContext, requested: SourceURLIdentity? = nil,
                        tombstone: Bool = false, lastFailure: FailureClassification?) throws -> CatalogSourceRecord {
        let generation = tombstone ? try successor(source.generation.rawValue, context) : source.generation.rawValue
        return try CatalogSourceRecord(installationID: source.installationID, id: source.id,
            originalURL: source.originalURL, requested: requested ?? source.requested, finalIdentity: source.finalIdentity,
            declaredGroup: source.declaredGroup, trust: source.trust, decisionID: source.decisionID,
            schemaDigest: source.schemaDigest, generation: .init(rawValue: generation),
            revision: successor(source.revision, context), lastGood: source.lastGood,
            applications: tombstone ? [] : source.applications, releases: tombstone ? [] : source.releases,
            validators: tombstone ? nil : source.validators, lastFailure: lastFailure, tombstoned: tombstone,
            authenticationHeritage: source.authenticationHeritage, featuredApps: tombstone ? nil : source.featuredApps,
            metadata: tombstone ? nil : source.metadata, news: tombstone ? nil : source.news)
    }

    private func registry() async throws -> CatalogRegistryRecord {
        guard let record = try await stored(.registry(installation.installationID)) else {
            return try CatalogRegistryRecord(installationID: installation.installationID, entries: [])
        }
        guard case .registry(let registry) = record else { throw catalogFailure(.integrityFailure) }
        return registry
    }

    private func updating(_ registry: CatalogRegistryRecord, with entry: CatalogRegistryEntry) throws -> CatalogRegistryRecord {
        try CatalogRegistryRecord(installationID: installation.installationID,
            entries: registry.entries.filter { $0.sourceID != entry.sourceID } + [entry], discovery: registry.discovery)
    }

    private func storedSource(_ id: SourceID) async throws -> CatalogSourceRecord? {
        guard let record = try await stored(.source(id)) else { return nil }
        guard case .source(let source) = record else { throw catalogFailure(.integrityFailure) }
        return source
    }

    private func activeSource(_ id: SourceID, _ context: CatalogRequestContext) async throws -> CatalogSourceRecord {
        guard let current = try await storedSource(id), !current.tombstoned, current.trust != .blocked else {
            throw catalogFailure(.unavailable, context)
        }
        guard current.generation == context.sourceGeneration else { throw catalogFailure(.staleGeneration, context) }
        return current
    }

    private func read(_ key: StoreRecordKey, scope: Scope, generations: ContextGenerations) async throws -> PrivateOwnerRecordRead? {
        let record = try await store.readHistorical(owner: .catalog, key: key, scope: scope, generations: generations)
        guard record?.quarantined != true else { throw catalogFailure(.integrityFailure) }
        return record
    }

    private func stored(_ key: CatalogOwnerKey) async throws -> CatalogOwnerRecord? {
        guard let row = try await read(.catalogOwner(installation.installationID, key), scope: installation,
                                        generations: ContextGenerations()) else { return nil }
        guard case .catalogOwner(let owner, let value) = row.historicalRecord,
              owner == installation.installationID, value.key == key else { throw catalogFailure(.integrityFailure) }
        return value
    }

    private func record(_ entry: CatalogOwnerRecord) -> OwnerStoreRecord {
        .catalogOwner(installation.installationID, entry)
    }

    private func begin(_ expected: StoreRevision, _ context: CatalogRequestContext,
                       physicalScope: Scope? = nil) async throws -> StoreRevision {
        let scope = physicalScope ?? installation
        let epoch = physicalScope == nil ? ContextGenerations() : context.generations
        try expected.validate(schema: schema, scope: scope, generations: epoch)
        let observed = try await store.recoveryStoreRevision(schema: schema)
        guard try await store.revision(for: scope, generations: epoch) == expected else {
            throw catalogFailure(.staleGeneration, context)
        }
        return observed
    }

    private func finishRead(_ observed: StoreRevision, _ context: CatalogRequestContext,
                            source: SourceID?, generation: SourceGeneration) async throws {
        try await check(context, source: source, current: generation)
        guard try await store.recoveryStoreRevision(schema: schema) == observed else {
            throw catalogFailure(.staleGeneration, context)
        }
        try check(context.deadline)
    }

    private func commit(_ changes: [OwnerStoreMutation], expected: StoreRevision, observed: StoreRevision,
                        context: CatalogRequestContext, batchID: UUID, deadline: MonotonicDeadline? = nil,
                        reference: CatalogCacheReference? = nil, releasingCache: Bool = false) async throws -> CommitReceipt {
        try await check(context, source: reference?.sourceID ?? context.scope.sourceID, allowUnassignedSource: true)
        let plan = try OwnerMutationPlan(id: batchID, owner: .catalog, operation: context.operation,
            scope: expected.scope, generations: expected.generations, deadline: deadline ?? context.deadline,
            mutations: changes)
        let receipt = try await store.commitCatalogOwnerMutation(plan, expected: expected, observed: observed,
            files: artifacts.configurationArtifactFiles, reference: reference, releasingCache: releasingCache)
        if case .unknown = receipt.disposition {
            // Cancellation cannot erase a write already submitted. Reconcile only the exact
            // existing ledger, and leave an inconclusive result available for owner recovery.
            let readback = await Task.detached { [store, schema] in
                try? await store.reconcileCatalogOwnerMutation(plan, expected: expected, schema: schema)
            }.value
            return readback ?? receipt
        }
        return receipt
    }

    private func check(_ context: CatalogRequestContext, source: SourceID?, current: SourceGeneration? = nil,
                       allowUnassignedSource: Bool = false) async throws {
        try check(context.deadline)
        guard context.scope.installationID == installation.installationID,
              context.scope.sourceID == source || (allowUnassignedSource && context.scope.sourceID == nil) else {
            throw catalogFailure(.staleGeneration, context)
        }
        _ = try StoreRevision(schemaID: schema.id, schemaVersion: schema.version, scope: context.scope,
            generations: context.generations, value: 0)
        let currentGenerations: ContextGenerations
        if let generations {
            currentGenerations = try await generations.currentGenerations(for: context.scope)
        } else {
            currentGenerations = ContextGenerations()
        }
        try context.validate(currentScope: context.scope, currentGenerations: currentGenerations,
                             currentSourceGeneration: current ?? context.sourceGeneration, at: clock.now())
    }

    private func check(_ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw catalogFailure(.cancelled) }
        if deadline.isExpired(at: clock.now()) { throw catalogFailure(.deadlineExceeded) }
    }
}

private func catalogFailure(_ code: FailureCode, _ context: CatalogRequestContext? = nil) -> Failure {
    Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .persistence,
        code: code, phase: .committing, retry: .never,
        effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
        operationID: context?.operation.operationID, scope: context?.scope)
}
