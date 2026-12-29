import Foundation
@_spi(PrivateStore) import ByStoreDomain

/// Reuse the Domain identity shared by event delivery and recovery discovery.
public typealias CommittedEventConsumerID = ByStoreDomain.CommittedEventConsumerID
typealias CommittedEventRecoveryMode = ByStoreDomain.CommittedEventRecoveryMode

/// Owner-bound coordinates for replaying one operation's committed event stream.
public struct CommittedEventReplayRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operationID: OperationID
    public let owner: OperationOwner
    public let scope: Scope
    public let generations: ContextGenerations
    public let after: EventSequence

    public init(
        operationID: OperationID,
        owner: OperationOwner,
        scope: Scope,
        generations: ContextGenerations,
        after: EventSequence
    ) {
        self.operationID = operationID
        self.owner = owner
        self.scope = scope
        self.generations = generations
        self.after = after
    }

    public var description: String { "CommittedEventReplayRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// A bounded page read from the durable committed-event log.
public struct CommittedEventReplayPage: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let events: [CommittedOperationEvent]
    public let cursor: EventSequence
    public let hasMore: Bool
    public let currentSnapshot: OperationSnapshot
    public let terminalSnapshot: OperationSnapshot?

    init(
        events: [CommittedOperationEvent],
        cursor: EventSequence,
        hasMore: Bool,
        currentSnapshot: OperationSnapshot,
        terminalSnapshot: OperationSnapshot?
    ) {
        self.events = events
        self.cursor = cursor
        self.hasMore = hasMore
        self.currentSnapshot = currentSnapshot
        self.terminalSnapshot = terminalSnapshot
    }

    public var description: String { "CommittedEventReplayPage(<redacted>)" }
    public var debugDescription: String { description }
}

/// Typed unavailable result for history that cannot be replayed from the requested cursor.
/// The snapshot was validated against the same owner, scope and generations as the request.
public struct CommittedEventResynchronization: Error, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let failure: Failure
    public let snapshot: OperationSnapshot
    public let earliestAvailableCursor: EventSequence?

    init(failure: Failure, snapshot: OperationSnapshot, earliestAvailableCursor: EventSequence?) {
        self.failure = failure
        self.snapshot = snapshot
        self.earliestAvailableCursor = earliestAvailableCursor
    }

    public var description: String { "CommittedEventResynchronization(<redacted>)" }
    public var debugDescription: String { description }
}

/// Owns replay, bounded observer lifetimes and projection acknowledgements over the existing
/// M17 journal. Operation state and event identity remain Domain-owned.
public actor CommittedEventOutbox {
    public static let observerBufferCapacity = 64
    public static let replayPageCapacity = 128

    private let journal: OperationJournalStore
#if DEBUG
    private var backpressureTerminationCount = 0
    private var backpressureTerminationWaiters: [CheckedContinuation<Void, Never>] = []
#endif

    public init(journal: OperationJournalStore) {
        self.journal = journal
    }

    /// Replays one bounded page. A missing retained event returns an owner-validated resync
    /// snapshot instead of silently skipping the gap.
    public func replay(_ request: CommittedEventReplayRequest) async throws -> ResultPage {
        let page = try await journal.readCommittedEventPage(
            request,
            limit: Self.replayPageCapacity
        )
        switch page {
        case .events(let events, let cursor, let hasMore, let currentSnapshot, let terminalSnapshot):
            return .events(CommittedEventReplayPage(
                events: events,
                cursor: cursor,
                hasMore: hasMore,
                currentSnapshot: currentSnapshot,
                terminalSnapshot: terminalSnapshot
            ))
        case .resynchronize(let snapshot, let earliestAvailableCursor):
            return .resynchronize(CommittedEventResynchronization(
                failure: CommittedEventOutboxFailure.make(
                    .unavailable,
                    operationID: request.operationID,
                    scope: request.scope
                ),
                snapshot: snapshot,
                earliestAvailableCursor: earliestAvailableCursor
            ))
        }
    }

    func diagnosticsCursor(for request: CommittedEventReplayRequest) async throws -> EventSequence? {
        try await journal.readConsumerAcknowledgement(request, consumer: .diagnostics)
    }

    /// Subscribes before reading durable history, closing the replay/live registration race.
    /// Detaching this stream never cancels or mutates the owning operation.
    public func events(
        for request: CommittedEventReplayRequest
    ) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        try await events(for: request, validateRegistration: {}, validateDelivery: {})
    }

    func events(
        for request: CommittedEventReplayRequest,
        validateRegistration: @Sendable () async throws -> Void,
        validateDelivery: @escaping @Sendable () async throws -> Void
    ) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        let subscription = try await journal.observeCommittedChanges(for: request.operationID)
        let journal = self.journal
        do {
            try await validateRegistration()
        } catch {
            await journal.detachCommittedChanges(subscription.id)
            throw error
        }
        let subscriptionID = subscription.id
        return AsyncThrowingStream(bufferingPolicy: .bufferingOldest(Self.observerBufferCapacity)) { continuation in
            let worker = Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                await self.runObservation(request, changes: subscription.stream, validateDelivery: validateDelivery,
                                          continuation: continuation)
            }
            continuation.onTermination = { @Sendable _ in
                worker.cancel()
                Task { await journal.detachCommittedChanges(subscriptionID) }
            }
        }
    }

    /// Applies and acknowledges one consumer in order. The supplied consumer must deduplicate
    /// by `(operationID, committedRevision)` because a crash or cancellation can occur after
    /// apply and before the durable acknowledgement. Only snapshot-replaceable consumers receive
    /// a resynchronization callback; event-required consumers replay every outstanding event.
    public func deliver(
        for request: CommittedEventReplayRequest,
        to consumer: CommittedEventConsumerID,
        apply: @escaping @Sendable (CommittedOperationEvent) async throws -> Void,
        applyResynchronization: (@Sendable (OperationSnapshot) async throws -> Void)? = nil
    ) async throws {
        let acknowledgement = try await journal.readConsumerAcknowledgement(request, consumer: consumer)
        var acknowledgedCursor = acknowledgement ?? EventSequence(rawValue: 0)
        var recoveryAttempts = 0
        let maximumRecoveryAttempts = 1

        while !Task.isCancelled {
            let deliveryRequest = CommittedEventReplayRequest(
                operationID: request.operationID,
                owner: request.owner,
                scope: request.scope,
                generations: request.generations,
                after: acknowledgedCursor
            )
            do {
                let stream = try await events(for: deliveryRequest)
                for try await event in stream {
                    guard !Task.isCancelled else {
                        throw CommittedEventOutboxFailure.make(
                            .cancelled,
                            operationID: request.operationID,
                            attemptID: event.attemptID,
                            scope: request.scope,
                            certainty: .cancelled
                        )
                    }
                    guard event.owner == request.owner,
                          event.operationID == request.operationID,
                          event.generations == request.generations,
                          event.committedRevision.rawValue > acknowledgedCursor.rawValue else {
                        throw CommittedEventOutboxFailure.make(
                            .staleGeneration,
                            operationID: request.operationID,
                            attemptID: event.attemptID,
                            scope: request.scope
                        )
                    }

                    try await apply(event)
                    guard !Task.isCancelled else {
                        throw CommittedEventOutboxFailure.make(
                            .cancelled,
                            operationID: request.operationID,
                            attemptID: event.attemptID,
                            scope: request.scope,
                            certainty: .cancelled
                        )
                    }
                    let acknowledgementRequest = CommittedEventReplayRequest(
                        operationID: request.operationID,
                        owner: request.owner,
                        scope: request.scope,
                        generations: request.generations,
                        after: acknowledgedCursor
                    )
                    let result = try await journal.acknowledgeConsumerEvent(
                        event,
                        request: acknowledgementRequest,
                        consumer: consumer
                    )
                    switch result {
                    case .acknowledged(let cursor):
                        acknowledgedCursor = cursor
                    case .unknown:
                        guard let reconciled = try await journal.readConsumerAcknowledgement(request, consumer: consumer),
                              reconciled.rawValue >= event.committedRevision.rawValue else {
                            throw CommittedEventOutboxFailure.make(
                                .unknownOutcome,
                                operationID: request.operationID,
                                attemptID: event.attemptID,
                                scope: request.scope,
                                certainty: .unknown
                            )
                        }
                        acknowledgedCursor = reconciled
                    }
                    guard !Task.isCancelled else {
                        throw CommittedEventOutboxFailure.make(
                            .cancelled,
                            operationID: request.operationID,
                            attemptID: event.attemptID,
                            scope: request.scope,
                            certainty: .cancelled
                        )
                    }
                    if event.isTerminal { return }
                }

                guard !Task.isCancelled else {
                    throw CommittedEventOutboxFailure.make(
                        .cancelled,
                        operationID: request.operationID,
                        scope: request.scope,
                        certainty: .cancelled
                    )
                }

                // A normally exhausted observation stream is not proof that the operation
                // completed. Reconcile the durable cursor and authoritative snapshot before
                // either accepting an already-acknowledged terminal result or retrying once.
                let durableCursor = try await journal.readConsumerAcknowledgement(request, consumer: consumer)
                guard !Task.isCancelled else {
                    throw CommittedEventOutboxFailure.make(
                        .cancelled,
                        operationID: request.operationID,
                        scope: request.scope,
                        certainty: .cancelled
                    )
                }
                if let durableCursor, durableCursor.rawValue > acknowledgedCursor.rawValue {
                    acknowledgedCursor = durableCursor
                }
                let reconciledRequest = CommittedEventReplayRequest(
                    operationID: request.operationID,
                    owner: request.owner,
                    scope: request.scope,
                    generations: request.generations,
                    after: acknowledgedCursor
                )
                switch try await replay(reconciledRequest) {
                case .resynchronize(let resynchronization):
                    throw resynchronization
                case .events(let page):
                    guard !Task.isCancelled else {
                        throw CommittedEventOutboxFailure.make(
                            .cancelled,
                            operationID: request.operationID,
                            attemptID: page.currentSnapshot.attemptID,
                            scope: request.scope,
                            certainty: .cancelled
                        )
                    }
                    if page.events.isEmpty,
                       page.currentSnapshot.state.isTerminal,
                       acknowledgedCursor == page.currentSnapshot.revision {
                        return
                    }
                    guard recoveryAttempts < maximumRecoveryAttempts else {
                        throw CommittedEventOutboxFailure.make(
                            .unavailable,
                            operationID: request.operationID,
                            attemptID: page.currentSnapshot.attemptID,
                            scope: request.scope,
                            retry: .safeRead,
                            recoveryAction: .retrySafeRead
                        )
                    }
                    recoveryAttempts += 1
                    continue
                }
            } catch let resynchronization as CommittedEventResynchronization {
                if let durableCursor = try await journal.readConsumerAcknowledgement(request, consumer: consumer),
                   durableCursor.rawValue > acknowledgedCursor.rawValue {
                    acknowledgedCursor = durableCursor
                }
                if consumer.recoveryMode == .replayRequired {
                    let recovery = try await replayOutstandingEvents(
                        for: request,
                        consumer: consumer,
                        startingAt: acknowledgedCursor,
                        apply: apply
                    )
                    acknowledgedCursor = recovery.cursor
                    if recovery.isTerminal { return }
                    continue
                }

                guard let applyResynchronization else { throw resynchronization }
                guard !Task.isCancelled else {
                    throw CommittedEventOutboxFailure.make(
                        .cancelled,
                        operationID: request.operationID,
                        attemptID: resynchronization.snapshot.attemptID,
                        scope: request.scope,
                        certainty: .cancelled
                    )
                }
                try await applyResynchronization(resynchronization.snapshot)
                guard !Task.isCancelled else {
                    throw CommittedEventOutboxFailure.make(
                        .cancelled,
                        operationID: request.operationID,
                        attemptID: resynchronization.snapshot.attemptID,
                        scope: request.scope,
                        certainty: .cancelled
                    )
                }
                let snapshotRequest = CommittedEventReplayRequest(
                    operationID: request.operationID,
                    owner: request.owner,
                    scope: request.scope,
                    generations: request.generations,
                    after: acknowledgedCursor
                )
                let result = try await journal.acknowledgeConsumerSnapshot(
                    resynchronization.snapshot,
                    request: snapshotRequest,
                    consumer: consumer
                )
                switch result {
                case .acknowledged(let cursor):
                    acknowledgedCursor = cursor
                case .unknown:
                    guard let reconciled = try await journal.readConsumerAcknowledgement(request, consumer: consumer),
                          reconciled.rawValue >= resynchronization.snapshot.revision.rawValue else {
                        throw CommittedEventOutboxFailure.make(
                            .unknownOutcome,
                            operationID: request.operationID,
                            attemptID: resynchronization.snapshot.attemptID,
                            scope: request.scope,
                            certainty: .unknown
                        )
                    }
                    acknowledgedCursor = reconciled
                }
                guard !Task.isCancelled else {
                    throw CommittedEventOutboxFailure.make(
                        .cancelled,
                        operationID: request.operationID,
                        attemptID: resynchronization.snapshot.attemptID,
                        scope: request.scope,
                        certainty: .cancelled
                    )
                }
                if resynchronization.snapshot.state.isTerminal { return }
            }
        }
        throw CommittedEventOutboxFailure.make(
            .cancelled,
            operationID: request.operationID,
            scope: request.scope,
            certainty: .cancelled
        )
    }

    public var description: String { "CommittedEventOutbox(<private>)" }
    public var debugDescription: String { description }

    private func replayOutstandingEvents(
        for request: CommittedEventReplayRequest,
        consumer: CommittedEventConsumerID,
        startingAt acknowledgedCursor: EventSequence,
        apply: @escaping @Sendable (CommittedOperationEvent) async throws -> Void
    ) async throws -> ReplayRecoveryResult {
        var cursor = acknowledgedCursor
        while !Task.isCancelled {
            let pageRequest = CommittedEventReplayRequest(
                operationID: request.operationID,
                owner: request.owner,
                scope: request.scope,
                generations: request.generations,
                after: cursor
            )
            switch try await replay(pageRequest) {
            case .resynchronize(let resynchronization):
                // An event-required consumer cannot recover missing history from a state snapshot.
                throw resynchronization
            case .events(let page):
                guard !page.events.isEmpty else {
                    guard page.cursor == cursor,
                          page.currentSnapshot.revision == cursor else {
                        throw CommittedEventOutboxFailure.make(
                            .integrityFailure,
                            operationID: request.operationID,
                            attemptID: page.currentSnapshot.attemptID,
                            scope: request.scope
                        )
                    }
                    return ReplayRecoveryResult(
                        cursor: cursor,
                        isTerminal: page.currentSnapshot.state.isTerminal && page.currentSnapshot.revision == cursor
                    )
                }

                for event in page.events {
                    guard !Task.isCancelled else {
                        throw CommittedEventOutboxFailure.make(
                            .cancelled,
                            operationID: request.operationID,
                            attemptID: event.attemptID,
                            scope: request.scope,
                            certainty: .cancelled
                        )
                    }
                    guard event.owner == request.owner,
                          event.operationID == request.operationID,
                          event.generations == request.generations,
                          event.committedRevision.rawValue == cursor.rawValue + 1 else {
                        throw CommittedEventOutboxFailure.make(
                            .staleGeneration,
                            operationID: request.operationID,
                            attemptID: event.attemptID,
                            scope: request.scope
                        )
                    }

                    try await apply(event)
                    guard !Task.isCancelled else {
                        throw CommittedEventOutboxFailure.make(
                            .cancelled,
                            operationID: request.operationID,
                            attemptID: event.attemptID,
                            scope: request.scope,
                            certainty: .cancelled
                        )
                    }
                    let acknowledgementRequest = CommittedEventReplayRequest(
                        operationID: request.operationID,
                        owner: request.owner,
                        scope: request.scope,
                        generations: request.generations,
                        after: cursor
                    )
                    let result = try await journal.acknowledgeConsumerEvent(
                        event,
                        request: acknowledgementRequest,
                        consumer: consumer
                    )
                    switch result {
                    case .acknowledged(let acknowledged):
                        cursor = acknowledged
                    case .unknown:
                        guard let reconciled = try await journal.readConsumerAcknowledgement(
                            acknowledgementRequest,
                            consumer: consumer
                        ), reconciled.rawValue >= event.committedRevision.rawValue else {
                            throw CommittedEventOutboxFailure.make(
                                .unknownOutcome,
                                operationID: request.operationID,
                                attemptID: event.attemptID,
                                scope: request.scope,
                                certainty: .unknown
                            )
                        }
                        cursor = reconciled
                    }
                    guard cursor.rawValue >= event.committedRevision.rawValue else {
                        throw CommittedEventOutboxFailure.make(
                            .integrityFailure,
                            operationID: request.operationID,
                            attemptID: event.attemptID,
                            scope: request.scope
                        )
                    }
                    if event.isTerminal { return ReplayRecoveryResult(cursor: cursor, isTerminal: true) }
                }

                if !page.hasMore {
                    if cursor.rawValue > page.currentSnapshot.revision.rawValue {
                        continue
                    }
                    guard cursor == page.currentSnapshot.revision else {
                        throw CommittedEventOutboxFailure.make(
                            .integrityFailure,
                            operationID: request.operationID,
                            attemptID: page.currentSnapshot.attemptID,
                            scope: request.scope
                        )
                    }
                    return ReplayRecoveryResult(
                        cursor: cursor,
                        isTerminal: page.currentSnapshot.state.isTerminal && cursor == page.currentSnapshot.revision
                    )
                }
            }
        }
        throw CommittedEventOutboxFailure.make(
            .cancelled,
            operationID: request.operationID,
            scope: request.scope,
            certainty: .cancelled
        )
    }

    private struct ReplayRecoveryResult {
        let cursor: EventSequence
        let isTerminal: Bool
    }

#if DEBUG
    func waitForBackpressureTerminationForTesting() async {
        if backpressureTerminationCount > 0 {
            backpressureTerminationCount -= 1
            return
        }
        await withCheckedContinuation { backpressureTerminationWaiters.append($0) }
    }

    private func recordBackpressureTerminationForTesting() {
        if backpressureTerminationWaiters.isEmpty {
            backpressureTerminationCount += 1
        } else {
            backpressureTerminationWaiters.removeFirst().resume()
        }
    }
#endif

    public enum ResultPage: Hashable, Sendable {
        case events(CommittedEventReplayPage)
        case resynchronize(CommittedEventResynchronization)
    }

    private func runObservation(
        _ request: CommittedEventReplayRequest,
        changes: AsyncStream<Void>,
        validateDelivery: @Sendable () async throws -> Void,
        continuation: AsyncThrowingStream<CommittedOperationEvent, Error>.Continuation
    ) async {
        var cursor = request.after
        do {
            while !Task.isCancelled {
                var drainedCurrentBoundary = false
                while !drainedCurrentBoundary && !Task.isCancelled {
                    let nextRequest = CommittedEventReplayRequest(
                        operationID: request.operationID,
                        owner: request.owner,
                        scope: request.scope,
                        generations: request.generations,
                        after: cursor
                    )
                    let result = try await replay(nextRequest)
                    try await validateDelivery()
                    if Task.isCancelled { break }
                    switch result {
                    case .resynchronize(let resync):
                        continuation.finish(throwing: resync)
                        return
                    case .events(let page):
                        if page.events.isEmpty {
                            if page.currentSnapshot.state.isTerminal {
                                continuation.finish()
                                return
                            }
                            drainedCurrentBoundary = true
                            continue
                        }
                        for event in page.events {
                            guard event.owner == request.owner,
                                  event.operationID == request.operationID,
                                  event.generations == request.generations else {
                                throw CommittedEventOutboxFailure.make(
                                    .staleGeneration,
                                    operationID: request.operationID,
                                    attemptID: event.attemptID,
                                    scope: request.scope
                                )
                            }
                            switch continuation.yield(event) {
                            case .enqueued:
                                cursor = event.committedRevision
                            case .dropped:
                                // bufferingOldest rejects the incoming event. Even when it is
                                // progress, do not move the replay cursor past it: finish with
                                // the latest committed snapshot so the consumer can coalesce to
                                // current state without hiding the newest progress or later effects.
                                let resync = CommittedEventResynchronization(
                                    failure: CommittedEventOutboxFailure.make(
                                        .unavailable,
                                        operationID: request.operationID,
                                        attemptID: event.attemptID,
                                        scope: request.scope
                                    ),
                                    snapshot: page.currentSnapshot,
                                    earliestAvailableCursor: nil
                                )
#if DEBUG
                                recordBackpressureTerminationForTesting()
#endif
                                continuation.finish(throwing: resync)
                                return
                            case .terminated:
                                return
                            @unknown default:
                                let resync = CommittedEventResynchronization(
                                    failure: CommittedEventOutboxFailure.make(
                                        .unavailable,
                                        operationID: request.operationID,
                                        attemptID: event.attemptID,
                                        scope: request.scope
                                    ),
                                    snapshot: page.currentSnapshot,
                                    earliestAvailableCursor: nil
                                )
#if DEBUG
                                recordBackpressureTerminationForTesting()
#endif
                                continuation.finish(throwing: resync)
                                return
                            }
                            if event.isTerminal {
                                continuation.finish()
                                return
                            }
                        }
                        drainedCurrentBoundary = !page.hasMore
                    }
                }
                if Task.isCancelled { break }
                var receivedChange = false
                for await _ in changes {
                    receivedChange = true
                    break
                }
                if !receivedChange { break }
            }
            // A normal end of the change signal is an observation interruption too. Close the
            // public stream so its consumer can reconcile durable state and decide whether to
            // retry; leaving it open would strand delivery indefinitely.
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }
}

enum CommittedEventConsumerAcknowledgementResult: Sendable {
    case acknowledged(EventSequence)
    case unknown
}

enum CommittedEventReplayStoragePage: Sendable {
    case events(
        [CommittedOperationEvent],
        cursor: EventSequence,
        hasMore: Bool,
        currentSnapshot: OperationSnapshot,
        terminalSnapshot: OperationSnapshot?
    )
    case resynchronize(snapshot: OperationSnapshot, earliestAvailableCursor: EventSequence?)
}

struct JournalStoredConsumerAcknowledgement: Codable, Hashable, Sendable {
    let consumer: CommittedEventConsumerID
    let operationID: OperationID
    let owner: String
    let scope: Scope
    let generations: ContextGenerations
    let cursor: EventSequence
    let attemptID: AttemptID
    let acknowledgedEventDigest: Data?
    let resynchronizedSnapshotDigest: Data?
}

enum CommittedEventOutboxFailure {
    static func make(
        _ code: FailureCode,
        operationID: OperationID? = nil,
        attemptID: AttemptID? = nil,
        scope: Scope? = nil,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition? = nil,
        recoveryAction: RecoveryAction? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .persistence,
                code: code,
                phase: .observing,
                retry: retry ?? (code == .unknownOutcome ? .afterReconciliation : .never),
                effectCertainty: certainty,
                recoveryAction: recoveryAction ?? (code == .unknownOutcome ? .reconcileEffect : .none)
            ),
            operationID: operationID,
            attemptID: attemptID,
            scope: scope
        )
    }
}

/// A coalescing wake-up signal. Durable replay, not this bounded signal, is authoritative.
actor CommittedEventChangeSignal {
    private static let maximumSubscribers = 256

    private struct Subscriber {
        let operationID: OperationID
#if DEBUG
        let registrationNumber: Int
#endif
        let continuation: AsyncStream<Void>.Continuation
    }

    private var subscribers: [UUID: Subscriber] = [:]
#if DEBUG
    private struct RegistrationWaiter {
        let target: Int
        let continuation: CheckedContinuation<Void, Never>
    }
    private var registrationCounts: [OperationID: Int] = [:]
    private var registrationWaiters: [OperationID: [RegistrationWaiter]] = [:]
    private var emptySubscriberWaiters: [OperationID: [CheckedContinuation<Void, Never>]] = [:]
#endif

    func stream(for operationID: OperationID) throws -> CommittedEventChangeSubscription {
        guard subscribers.count < Self.maximumSubscribers else {
            throw CommittedEventOutboxFailure.make(.unavailable, operationID: operationID)
        }
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
#if DEBUG
        let registrationNumber = registrationCounts[operationID, default: 0] + 1
        registrationCounts[operationID] = registrationNumber
        subscribers[id] = Subscriber(
            operationID: operationID,
            registrationNumber: registrationNumber,
            continuation: continuation
        )
        let count = registrationNumber
        let ready = registrationWaiters[operationID, default: []].filter { $0.target <= count }
        registrationWaiters[operationID]?.removeAll { $0.target <= count }
        ready.forEach { $0.continuation.resume() }
#else
        subscribers[id] = Subscriber(operationID: operationID, continuation: continuation)
#endif
        continuation.onTermination = { @Sendable _ in
            Task { await self.remove(id) }
        }
        return CommittedEventChangeSubscription(id: id, stream: stream)
    }

    func signal(_ operationID: OperationID) {
        for subscriber in subscribers.values where subscriber.operationID == operationID {
            _ = subscriber.continuation.yield(())
        }
    }

    func remove(_ id: UUID) {
        guard let removed = subscribers.removeValue(forKey: id) else { return }
        removed.continuation.finish()
#if DEBUG
        if !subscribers.values.contains(where: { $0.operationID == removed.operationID }) {
            let waiters = emptySubscriberWaiters.removeValue(forKey: removed.operationID) ?? []
            waiters.forEach { $0.resume() }
        }
#endif
    }

#if DEBUG
    func registrationCountForTesting(operationID: OperationID) -> Int {
        registrationCounts[operationID, default: 0]
    }

    func waitForRegistrationCountForTesting(operationID: OperationID, atLeast target: Int) async {
        guard registrationCounts[operationID, default: 0] < target else { return }
        await withCheckedContinuation { continuation in
            registrationWaiters[operationID, default: []].append(
                RegistrationWaiter(target: target, continuation: continuation)
            )
        }
    }

    func finishObserverForTesting(operationID: OperationID, registrationNumber: Int) {
        guard let match = subscribers.first(where: { id, subscriber in
            subscriber.operationID == operationID && subscriber.registrationNumber == registrationNumber
        }) else { return }
        remove(match.key)
    }

    func waitForNoSubscribersForTesting(operationID: OperationID) async {
        guard subscribers.values.contains(where: { $0.operationID == operationID }) else { return }
        await withCheckedContinuation { continuation in
            emptySubscriberWaiters[operationID, default: []].append(continuation)
        }
    }
#endif
}

struct CommittedEventChangeSubscription: Sendable {
    let id: UUID
    let stream: AsyncStream<Void>
}
