import ByStoreDomain
import Foundation

/// A stage is immutable. It cannot grant consent, rewrite a candidate or submit an effect.
public struct StagedSourceAddition: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let candidate: SourceCandidate
    public let consent: SourceConsent

    public init(candidate: SourceCandidate, consent: SourceConsent) {
        self.candidate = candidate
        self.consent = consent
    }

    public var description: String { "StagedSourceAddition(<redacted>)" }
    public var debugDescription: String { description }
}

public enum SourceAdditionOutcome: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case added(SourceID)
    case failed(Failure)
    case notAttempted

    public var description: String {
        switch self {
        case .added: "SourceAdditionOutcome.added"
        case .failed(let failure): "SourceAdditionOutcome.failed(\(failure.code))"
        case .notAttempted: "SourceAdditionOutcome.notAttempted"
        }
    }

    public var debugDescription: String { description }
}

/// Keeps the original operation and candidate identity even if the outcome is uncertain.
public struct SourceAdditionReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let candidateID: UUID
    public let operation: OperationIdentity
    public let outcome: SourceAdditionOutcome

    fileprivate init(_ candidate: SourceCandidate, outcome: SourceAdditionOutcome) {
        candidateID = candidate.id
        operation = candidate.context.operation
        self.outcome = outcome
    }

    public var description: String { "SourceAdditionReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

/// Read-only previews and an explicitly authorized sequence of independent M09 admissions.
public struct SourceDiscoveryRegistry: Sendable {
    private let scope: Scope
    private let reader: any SourceDiscoveryReader
    private let store: any SourceDiscoveryStore
    private let configuration: any ConfigurationPort
    private let catalog: any CatalogPort
    private let clock: any MonotonicClock

    public init(installation: InstallationID, reader: any SourceDiscoveryReader, store: any SourceDiscoveryStore,
                configuration: any ConfigurationPort, catalog: any CatalogPort, clock: any MonotonicClock) throws {
        scope = try Scope(installationID: installation)
        self.reader = reader
        self.store = store
        self.configuration = configuration
        self.catalog = catalog
        self.clock = clock
    }

    public func snapshot(before deadline: MonotonicDeadline) async throws -> SourceDiscoverySnapshot {
        try check(deadline)
        let value: SourceDiscoverySnapshot
        do {
            value = try await store.discoverySnapshot(for: scope, before: deadline)
        } catch let error as Failure {
            throw error
        } catch {
            try check(deadline)
            throw failure(.persistenceFailure)
        }
        try check(deadline)
        guard value.revision.scope == scope, value.revision.generations == ContextGenerations() else {
            throw failure(.staleGeneration)
        }
        return value
    }

    /// The last-good feed remains active until the same writer commits a complete replacement.
    /// The receipt carries any unknown result and must be reconciled before another owner attempt.
    public func refresh(context: CatalogRequestContext, configurationRevision: ConfigurationRevision,
                        batchID: UUID) async throws -> CommitReceipt {
        guard context.scope == scope, context.generations == ContextGenerations() else {
            throw failure(.staleGeneration, context: context)
        }
        let previous = try await snapshot(before: context.deadline)
        let preferences: M09GlobalConfiguration
        let data: Data
        do {
            preferences = try await M09Settings.loadGlobalConfiguration(
                from: configuration, expectedScope: SettingScope(identity: scope), expectedRevision: configurationRevision
            )
            try check(context.deadline, context: context)
            data = try await reader.readDiscoveryFeed(
                bypassingCache: preferences.responseCachingDisabled, deadline: context.deadline
            )
        } catch let error as Failure {
            throw error
        } catch {
            try check(context.deadline, context: context)
            throw failure(.transportFailure, context: context)
        }
        try check(context.deadline, context: context)
        let feed = try Self.decode(data, context: context)
        try check(context.deadline, context: context)
        do {
            return try await store.commitDiscovery(feed, replacing: previous.revision, context: context, batchID: batchID)
        } catch let error as Failure {
            throw error
        } catch {
            throw failure(.unknownOutcome, context: context)
        }
    }

    public func preview(_ input: SourceInput) async throws -> SourceCandidate {
        try validate(input.context)
        let requested = try catalog.normalize(input.url)
        let observed = try await snapshot(before: input.context.deadline)
        guard observed.feed?.blocks(requested) != true else { throw failure(.userRejected, context: input.context) }
        let candidate: SourceCandidate
        do {
            candidate = try await catalog.preview(input)
        } catch let error as Failure {
            throw error
        } catch {
            try check(input.context.deadline, context: input.context)
            throw failure(.transportFailure, context: input.context)
        }
        try validate(input.context)
        guard candidate.context == input.context, candidate.requestIdentity == requested else {
            throw failure(.staleGeneration, context: input.context)
        }
        let latest = try await snapshot(before: input.context.deadline)
        guard latest.feed?.blocks(candidate) != true else { throw failure(.userRejected, context: input.context) }
        return candidate
    }

    public func addStaged(_ staged: [StagedSourceAddition]) async throws -> [SourceAdditionReceipt] {
        if Task.isCancelled { throw failure(.cancelled) }
        guard staged.count <= OwnerMutationPlan.maximumMutations else { throw failure(.invalidInput) }
        let candidates = staged.map(\.candidate)
        let identities = candidates.flatMap { Set([$0.requestIdentity.normalizedURL, $0.finalIdentity.normalizedURL]) }
        guard Set(candidates.map(\.id)).count == staged.count,
              Set(candidates.map(\.context.operation.operationID)).count == staged.count,
              Set(staged.map(\.consent.decisionID)).count == staged.count,
              Set(identities).count == identities.count else { throw failure(.duplicateIdentity) }
        for item in staged {
            try validate(item.candidate.context)
            let context = item.candidate.context
            try item.consent.validate(for: item.candidate, currentScope: context.scope, currentGenerations: context.generations,
                                      currentSourceGeneration: context.sourceGeneration, at: clock.now())
        }

        var receipts: [SourceAdditionReceipt] = []
        var stopped = false
        for item in staged {
            let context = item.candidate.context
            if stopped || Task.isCancelled {
                receipts.append(SourceAdditionReceipt(item.candidate, outcome: .notAttempted))
                continue
            }
            var ownerStarted = false
            do {
                let current = try await snapshot(before: context.deadline)
                guard current.feed?.blocks(item.candidate) != true else {
                    throw failure(.userRejected, context: context)
                }
                try validate(context)
                try item.consent.validate(for: item.candidate, currentScope: context.scope,
                    currentGenerations: context.generations, currentSourceGeneration: context.sourceGeneration, at: clock.now())
                ownerStarted = true
                let source = try await catalog.add(item.candidate, consent: item.consent)
                receipts.append(SourceAdditionReceipt(item.candidate, outcome: .added(source)))
            } catch {
                let result = error as? Failure
                    ?? failure(ownerStarted ? .unknownOutcome : .unavailable, context: context)
                receipts.append(SourceAdditionReceipt(item.candidate, outcome: .failed(result)))
                stopped = result.code == .cancelled || result.effectCertainty == .unknown || result.effectCertainty == .partial
            }
        }
        return receipts
    }

    private func validate(_ context: CatalogRequestContext) throws {
        try check(context.deadline, context: context)
        guard context.scope.installationID == scope.installationID, context.scope.sourceID == nil, context.scope.appID == nil else {
            throw failure(.staleGeneration, context: context)
        }
    }

    private func check(_ deadline: MonotonicDeadline, context: CatalogRequestContext? = nil) throws {
        if Task.isCancelled { throw failure(.cancelled, context: context) }
        if deadline.isExpired(at: clock.now()) { throw failure(.deadlineExceeded, context: context) }
    }

    private static func decode(_ data: Data, context: CatalogRequestContext) throws -> SourceDiscoveryFeed {
        guard UInt64(data.count) <= FetchPolicy.maximumResponseBytes else {
            throw failure(.invalidInput, context: context)
        }
        do {
            return try JSONDecoder().decode(SourceDiscoveryFeed.self, from: data)
        } catch SourceDiscoveryValidationFailure.duplicateEntry {
            throw failure(.duplicateIdentity, context: context)
        } catch {
            throw failure(.invalidInput, context: context)
        }
    }

    private func failure(_ code: FailureCode, context: CatalogRequestContext? = nil) -> Failure {
        Self.failure(code, context: context)
    }

    private static func failure(_ code: FailureCode, context: CatalogRequestContext? = nil) -> Failure {
        let classification: FailureClassification
        switch code {
        case .cancelled, .deadlineExceeded:
            classification = .init(domain: .cancellation, code: code, phase: .acquiring, retry: .newAttempt,
                effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .startNewAttempt)
        case .unknownOutcome:
            classification = .init(domain: .application, code: code, phase: .observing, retry: .afterReconciliation,
                effectCertainty: .unknown, recoveryAction: .reconcileEffect)
        case .transportFailure:
            classification = .init(domain: .transport, code: code, phase: .acquiring, retry: .safeRead,
                effectCertainty: .unavailable, recoveryAction: .retrySafeRead)
        default:
            classification = .init(domain: .application, code: code, phase: .validating, retry: .never,
                effectCertainty: .unavailable, recoveryAction: .none)
        }
        return Failure(classification: classification, operationID: context?.operation.operationID,
                       attemptID: context?.operation.attemptID, scope: context?.scope)
    }
}
