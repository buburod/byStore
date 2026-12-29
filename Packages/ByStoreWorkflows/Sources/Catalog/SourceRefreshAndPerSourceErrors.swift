@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// Scoped refresh accepts the existing fetch policy and its frozen M02 source override.
@_spi(PrivateStore)
public struct SourceRefreshRequest: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let sourceID: SourceID
    public let policy: FetchPolicy
    public let configuration: M09ResolvedSourceConfiguration

    public init(policy: FetchPolicy, configuration: M09ResolvedSourceConfiguration) throws {
        let context = policy.context
        guard let id = context.scope.sourceID, context.scope == configuration.sourceScope.identity,
              policy.responseCachingDisabled == configuration.responseCachingDisabled else {
            throw refreshFailure(.staleGeneration, context)
        }
        sourceID = id
        self.policy = policy
        self.configuration = configuration
    }

    fileprivate var writeID: UUID {
        policy.context.operation.requestID?.rawValue ?? policy.context.operation.attemptID.rawValue
    }

    public var description: String { "SourceRefreshRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// The anonymous transport sends conditional fields only to the exact URL in input.
@_spi(PrivateStore)
public struct SourceRefreshFetchRequest: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let input: SourceInput
    public let policy: FetchPolicy
    public let approvedFinalIdentity: SourceURLIdentity
    public let validators: CatalogHTTPValidators?

    fileprivate init(input: SourceInput, policy: FetchPolicy, approvedFinalIdentity: SourceURLIdentity,
                     validators: CatalogHTTPValidators?) {
        self.input = input
        self.policy = policy
        self.approvedFinalIdentity = approvedFinalIdentity
        self.validators = validators
    }

    public var description: String { "SourceRefreshFetchRequest(<redacted>)" }
    public var debugDescription: String { description }
}

@_spi(PrivateStore)
public enum SourceRefreshResponse: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case feed(SourceFeedResponse)
    case notModified(finalURL: URL)

    public var description: String { "SourceRefreshResponse(<redacted>)" }
    public var debugDescription: String { description }
}

@_spi(PrivateStore)
public struct SourceRefreshResult: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Outcome: Sendable {
        case updated(CatalogRevision)
        case unchanged(CatalogRevision)
        case failed(Failure, lastGood: CatalogRevision?)
    }

    public let sourceID: SourceID
    public let operation: OperationIdentity
    public let outcome: Outcome
    public let receipt: CommitReceipt?
    /// Retains the exact write key even when the owner could not supply a receipt.
    public let attemptedBatchID: UUID?
    /// A failed error-recording attempt cannot replace the original source failure.
    public let recordingFailure: Failure?

    fileprivate init(_ request: SourceRefreshRequest, outcome: Outcome, receipt: CommitReceipt? = nil,
                     attemptedBatchID: UUID? = nil, recordingFailure: Failure? = nil) {
        sourceID = request.sourceID
        operation = request.policy.context.operation
        self.outcome = outcome
        self.receipt = receipt
        self.attemptedBatchID = attemptedBatchID ?? receipt?.batchID
        self.recordingFailure = recordingFailure
    }

    public var description: String { "SourceRefreshResult(<redacted>)" }
    public var debugDescription: String { description }
}

/// M09 fetches independent sources concurrently. The existing writer receives one exact CAS at a time
/// for this batch so a successful or failed source cannot replace a different source's last-good corpus.
@_spi(PrivateStore)
public actor SourceRefreshAndPerSourceErrors {
    public typealias Baseline = (source: CatalogSourceRecord, registry: CatalogRegistryRecord, revision: StoreRevision)
    public typealias Observe = @Sendable (FetchPolicy) async throws -> Baseline
    public typealias Fetch = @Sendable (SourceRefreshFetchRequest) async throws -> SourceRefreshResponse
    public typealias Merge = @Sendable (CatalogCorpus, FetchPolicy, StoreRevision, UUID) async throws -> CommitReceipt
    public typealias Confirm = @Sendable (CatalogRevision, CatalogHTTPValidators, FetchPolicy, StoreRevision, UUID) async throws -> CommitReceipt?
    public typealias RecordFailure = @Sendable (FailureClassification, FetchPolicy, StoreRevision, UUID) async throws -> CommitReceipt

    private static let concurrentFetches = 4
    private let installation: InstallationID
    private let clock: any MonotonicClock
    private let observe: Observe
    private let fetch: Fetch
    private let merge: Merge
    private let confirm: Confirm
    private let recordFailure: RecordFailure
    private var activeSources: [SourceID: SourceGeneration] = [:]
    private var activeFetches: [SourceID: Task<SourceRefreshResponse, Error>] = [:]
    private var removedSources: Set<SourceID> = []

    public init(installation: InstallationID, clock: any MonotonicClock,
                observe: @escaping Observe, fetch: @escaping Fetch, merge: @escaping Merge,
                confirm: @escaping Confirm, recordFailure: @escaping RecordFailure) {
        self.installation = installation
        self.clock = clock
        self.observe = observe
        self.fetch = fetch
        self.merge = merge
        self.confirm = confirm
        self.recordFailure = recordFailure
    }

    /// Outcomes preserve request order even when transport finishes in another order.
    public func refresh(_ requests: [SourceRefreshRequest]) async throws -> [SourceRefreshResult] {
        guard !requests.isEmpty else { throw refreshFailure(.unavailable, nil) }
        let ids = Set(requests.map(\.sourceID))
        guard requests.count <= OwnerMutationPlan.maximumMutations else {
            throw refreshFailure(.invalidInput, requests.first?.policy.context)
        }
        let writeIDs = Set(requests.map(\.writeID))
        guard ids.count == requests.count, writeIDs.count == requests.count else {
            throw refreshFailure(.duplicateIdentity, requests.first?.policy.context)
        }

        let admitted = ids.subtracting(activeSources.keys)
        for request in requests where admitted.contains(request.sourceID) {
            activeSources[request.sourceID] = request.policy.context.sourceGeneration
        }
        defer {
            for id in admitted {
                activeSources[id] = nil
                removedSources.remove(id)
            }
        }
        return try await withThrowingTaskGroup(of: (Int, Prepared).self) { tasks in
            var remaining = requests.enumerated().makeIterator()
            for _ in 0..<Self.concurrentFetches {
                guard let (index, request) = remaining.next() else { break }
                tasks.addTask { (index, await self.prepare(request, admitted: admitted.contains(request.sourceID))) }
            }
            var completed: [Int: SourceRefreshResult] = [:]
            for try await (index, preparation) in tasks {
                completed[index] = await publish(preparation, request: requests[index])
                if let (nextIndex, next) = remaining.next() {
                    tasks.addTask { (nextIndex, await self.prepare(next, admitted: admitted.contains(next.sourceID))) }
                }
            }
            guard completed.count == requests.count else {
                throw refreshFailure(.invariantViolation, requests.first?.policy.context)
            }
            return completed.sorted { $0.key < $1.key }.map(\.value)
        }
    }

    /// Called after the catalog writer confirms the exact source generation was removed.
    public func cancelForRemoval(_ source: SourceID, generation: SourceGeneration) {
        guard activeSources[source] == generation else { return }
        removedSources.insert(source)
        activeFetches[source]?.cancel()
    }

    private func fetchCurrent(_ request: SourceRefreshFetchRequest, source: SourceID) async throws -> SourceRefreshResponse {
        let context = request.input.context
        try checkRemoval(source, context: context)
        try request.policy.validate(sourceID: source, at: clock.now())
        let fetch = self.fetch
        let clock = self.clock
        let work = Task {
            try request.policy.validate(sourceID: source, at: clock.now())
            let response: Result<SourceRefreshResponse, Error>
            do {
                response = .success(try await fetch(request))
            } catch {
                response = .failure(error)
            }
            // The transport can cancel its own task. Validate on that task before its
            // result crosses back to the refresh worker.
            try request.policy.validate(sourceID: source, at: clock.now())
            return try response.get()
        }
        activeFetches[source] = work
        defer { activeFetches[source] = nil }
        do {
            let response = try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
            try checkRemoval(source, context: context)
            return response
        } catch {
            try checkRemoval(source, context: context)
            throw error
        }
    }

    private func checkRemoval(_ source: SourceID, context: CatalogRequestContext) throws {
        if removedSources.contains(source) { throw refreshFailure(.cancelled, context) }
    }

    private struct Prepared: Sendable {
        enum Change: Sendable {
            case corpus(CatalogCorpus, [SourceURLIdentity])
            case notModified(CatalogRevision, CatalogHTTPValidators)
            case failed(Failure)
        }

        let source: CatalogSourceRecord?
        let change: Change
    }

    private nonisolated func prepare(_ request: SourceRefreshRequest, admitted: Bool) async -> Prepared {
        let policy = request.policy
        let context = policy.context
        var observed: CatalogSourceRecord?
        do {
            try check(request)
            guard admitted else { throw refreshFailure(.unavailable, context) }
            let baseline = try await current(request)
            observed = baseline.source
            let source = baseline.source
            try authorizeRoute([source.requested, source.finalIdentity], in: baseline.registry, request: request)
            guard let url = source.requested.requestURL else { throw refreshFailure(.invalidInput, context) }
            // Validators belong to the final URL. A redirected source refreshes unconditionally.
            let validators = conditionalValidators(source, policy: policy)
            let input = SourceInput(url: url, context: context)
            let response: SourceRefreshResponse
            do {
                response = try await fetchCurrent(.init(input: input, policy: policy,
                    approvedFinalIdentity: source.finalIdentity, validators: validators), source: source.id)
            } catch {
                try check(request)
                throw bind(error, fallback: .transportFailure, context: context)
            }
            try check(request)
            switch response {
            case .feed(let feed):
                let final = try validatedCatalogFeedRoute(requested: source.requested, finalURL: feed.finalURL,
                    redirects: feed.redirects, policy: policy)
                guard final == source.finalIdentity else { throw refreshFailure(.conflictingIdentity, context) }
                let route = [source.requested] + feed.redirects.map(\.to)
                try authorizeRoute(route, in: baseline.registry, request: request)
                let decoded = try ConditionalSourceFlavorValidation.decodeForAdmission(feed.data, input: input, policy: policy, clock: clock)
                guard decoded.groupID == source.declaredGroup, decoded.validation.isAdmissible else {
                    throw refreshFailure(.conflictingIdentity, context)
                }
                let (next, overflow) = source.revision.addingReportingOverflow(1)
                guard !overflow else { throw refreshFailure(.invariantViolation, context) }
                let revision = CatalogRevision(sourceID: source.id, revision: next,
                    sourceGeneration: source.generation, corpusDigest: decoded.payloadDigest)
                let schema = try LegacyAndModernSourceFormats.digest(Data(String(decoded.schemaVersion).utf8))
                let corpus = try SourceAddValidation.projectCorpus(decoded, revision: revision, schema: schema,
                    validators: policy.responseCachingDisabled ? nil : feed.validators)
                try check(request)
                return Prepared(source: source, change: .corpus(corpus, route))
            case .notModified(let url):
                guard let validators, let retained = source.lastGood,
                      try SourceURLIdentity(normalizing: url) == source.finalIdentity else {
                    throw refreshFailure(.invalidInput, context)
                }
                return Prepared(source: source, change: .notModified(retained, validators))
            }
        } catch {
            return Prepared(source: observed, change: .failed(bind(error, fallback: .invalidInput, context: context)))
        }
    }

    private func publish(_ preparation: Prepared, request: SourceRefreshRequest) async -> SourceRefreshResult {
        let context = request.policy.context
        if case .failed(let failure) = preparation.change {
            return await retainFailure(failure, from: preparation.source, request: request)
        }
        var attemptedBatchID: UUID?
        do {
            try checkRemoval(request.sourceID, context: context)
            let current = try await current(request)
            try checkRemoval(request.sourceID, context: context)
            guard current.source == preparation.source else { throw refreshFailure(.staleGeneration, context) }
            let batchID = request.writeID
            let commit: CommitReceipt?
            let outcome: SourceRefreshResult.Outcome
            let revision: CatalogRevision
            switch preparation.change {
            case .corpus(let corpus, let route):
                try authorizeRoute(route, in: current.registry, request: request)
                try check(request)
                attemptedBatchID = batchID
                commit = try await dispatch(request, expected: current.revision, batchID: batchID) {
                    try await merge(corpus, request.policy, current.revision, batchID)
                }
                outcome = .updated(corpus.revision)
                revision = corpus.revision
            case .notModified(let retained, let validators):
                try authorizeRoute([current.source.finalIdentity], in: current.registry, request: request)
                try check(request)
                attemptedBatchID = batchID
                commit = try await dispatch(request, expected: current.revision, batchID: batchID) {
                    try await confirm(retained, validators, request.policy, current.revision, batchID)
                }
                outcome = .unchanged(retained)
                revision = retained
            case .failed(let failure):
                return SourceRefreshResult(request, outcome: .failed(failure, lastGood: preparation.source?.lastGood))
            }
            if let commit, case .unknown(let failure) = commit.disposition {
                return SourceRefreshResult(request, outcome: .failed(bind(failure, fallback: .unknownOutcome, context: context),
                    lastGood: preparation.source?.lastGood), receipt: commit, attemptedBatchID: attemptedBatchID)
            }
            do {
                try check(request)
                try checkRemoval(request.sourceID, context: context)
            } catch {
                let interruption = bind(error, fallback: .persistenceFailure, context: context)
                let failure = commit == nil ? interruption : refreshFailure(interruption.code, context, certainty: .confirmed)
                return SourceRefreshResult(request, outcome: .failed(failure, lastGood: revision), receipt: commit, attemptedBatchID: attemptedBatchID)
            }
            return SourceRefreshResult(request, outcome: outcome, receipt: commit, attemptedBatchID: attemptedBatchID)
        } catch {
            return SourceRefreshResult(request, outcome: .failed(bind(error, fallback: .persistenceFailure, context: context),
                lastGood: preparation.source?.lastGood), attemptedBatchID: attemptedBatchID)
        }
    }

    private func retainFailure(_ primary: Failure, from baseline: CatalogSourceRecord?,
                               request: SourceRefreshRequest) async -> SourceRefreshResult {
        let context = request.policy.context
        let outcome = SourceRefreshResult.Outcome.failed(primary, lastGood: baseline?.lastGood)
        guard let baseline, primary.code != .cancelled, primary.code != .deadlineExceeded else {
            return SourceRefreshResult(request, outcome: outcome)
        }
        var attemptedBatchID: UUID?
        do {
            try checkRemoval(request.sourceID, context: context)
            let latest = try await current(request)
            try checkRemoval(request.sourceID, context: context)
            guard latest.source == baseline else { throw refreshFailure(.staleGeneration, context) }
            try check(request)
            let batchID = request.writeID
            attemptedBatchID = batchID
            let receipt = try await dispatch(request, expected: latest.revision, batchID: batchID) {
                try await recordFailure(primary.classification, request.policy, latest.revision, batchID)
            }
            if let receipt, case .unknown(let failure) = receipt.disposition {
                return SourceRefreshResult(request, outcome: outcome, receipt: receipt, attemptedBatchID: attemptedBatchID,
                    recordingFailure: bind(failure, fallback: .unknownOutcome, context: context))
            }
            return SourceRefreshResult(request, outcome: outcome, receipt: receipt, attemptedBatchID: attemptedBatchID)
        } catch {
            return SourceRefreshResult(request, outcome: outcome, attemptedBatchID: attemptedBatchID,
                recordingFailure: bind(error, fallback: .persistenceFailure, context: context))
        }
    }

    private func dispatch(_ request: SourceRefreshRequest, expected: StoreRevision, batchID: UUID,
                          write: () async throws -> CommitReceipt?) async throws -> CommitReceipt? {
        let context = request.policy.context
        do {
            let receipt = try await write()
            if let receipt, receipt.batchID != batchID || receipt.expectedRevision != expected {
                throw refreshFailure(.unknownOutcome, context)
            }
            return receipt
        } catch let failure as Failure {
            throw bind(failure, fallback: .unknownOutcome, context: context)
        } catch {
            throw refreshFailure(.unknownOutcome, context)
        }
    }

    private nonisolated func current(_ request: SourceRefreshRequest) async throws -> Baseline {
        let context = request.policy.context
        try check(request)
        let baseline: Baseline
        do {
            baseline = try await observe(request.policy)
        } catch {
            try check(request)
            throw bind(error, fallback: .persistenceFailure, context: context)
        }
        try check(request)
        let source = baseline.source
        let installationScope = try Scope(installationID: installation)
        guard source.id == request.sourceID, source.installationID == installation,
              source.generation == context.sourceGeneration, source.revision == request.policy.expectedRevision,
              !source.tombstoned, baseline.registry.installationID == installation,
              baseline.revision.scope == installationScope, baseline.revision.generations == .init(),
              let entry = baseline.registry.entries.first(where: { $0.sourceID == source.id }),
              entry.identities.current == source.requested, entry.finalIdentity == source.finalIdentity else {
            throw refreshFailure(.staleGeneration, context)
        }
        guard source.trust != .blocked else { throw refreshFailure(.userRejected, context) }
        return baseline
    }

    private nonisolated func authorizeRoute(_ identities: [SourceURLIdentity], in registry: CatalogRegistryRecord,
                                            request: SourceRefreshRequest) throws {
        let context = request.policy.context
        if let discovered = registry.discovery, identities.contains(where: discovered.blocks) {
            throw refreshFailure(.userRejected, context)
        }
        guard !registry.entries.contains(where: { entry in
            entry.sourceID != request.sourceID && identities.contains {
                entry.identities.accepts($0) || entry.finalIdentity.normalizedURL == $0.normalizedURL
            }
        }) else { throw refreshFailure(.conflictingIdentity, context) }
    }

    private nonisolated func check(_ request: SourceRefreshRequest) throws {
        guard request.policy.context.scope.installationID == installation else {
            throw refreshFailure(.staleGeneration, request.policy.context)
        }
        try request.policy.validate(sourceID: request.sourceID, at: clock.now())
    }

    private nonisolated func conditionalValidators(_ source: CatalogSourceRecord, policy: FetchPolicy) -> CatalogHTTPValidators? {
        guard !policy.responseCachingDisabled, source.requested == source.finalIdentity, source.lastGood != nil,
              let value = source.validators, value.entityTag != nil || value.lastModified != nil else { return nil }
        return value
    }

    private nonisolated func bind(_ error: any Error, fallback: FailureCode, context: CatalogRequestContext) -> Failure {
        let failure = (error as? Failure) ?? refreshFailure(fallback, context)
        return Failure(classification: failure.classification, operationID: context.operation.operationID,
                       attemptID: context.operation.attemptID, scope: context.scope, backendCode: failure.backendCode)
    }
}

private func refreshFailure(_ code: FailureCode, _ context: CatalogRequestContext?,
                            certainty: EffectCertainty = .unavailable) -> Failure {
    let domain: FailureDomain
    let phase: FailurePhase
    switch code {
    case .cancelled, .deadlineExceeded: (domain, phase) = (.cancellation, .validating)
    case .unknownOutcome, .persistenceFailure: (domain, phase) = (.persistence, .committing)
    case .transportFailure: (domain, phase) = (.transport, .acquiring)
    default: (domain, phase) = (.application, .validating)
    }
    let effect = code == .unknownOutcome ? EffectCertainty.unknown : certainty
    let reconcile = effect == .unknown || effect == .confirmed
    let classification = FailureClassification(domain: domain, code: code, phase: phase,
        retry: reconcile ? .afterReconciliation : code == .transportFailure ? .safeRead : .never,
        effectCertainty: effect, recoveryAction: reconcile ? .reconcileEffect : code == .transportFailure ? .retrySafeRead : .none)
    return Failure(classification: classification, operationID: context?.operation.operationID,
        attemptID: context?.operation.attemptID, scope: context?.scope)
}
