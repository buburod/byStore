import Foundation
import ByStoreDomain

struct DeterministicTestClock: MonotonicClock, Sendable {
    let instant: MonotonicInstant

    func now() -> MonotonicInstant {
        instant
    }
}

/// Stable typed identifiers with a recognizable synthetic UUID namespace.
struct DeterministicTestIdentifiers: Sendable {
    let namespace: UInt8

    func installation(_ ordinal: UInt32 = 1) -> InstallationID {
        InstallationID(rawValue: uuid(kind: 1, ordinal: ordinal))
    }

    func account(_ ordinal: UInt32 = 1) -> AccountID {
        AccountID(rawValue: uuid(kind: 2, ordinal: ordinal))
    }

    func device(_ ordinal: UInt32 = 1) -> DeviceID {
        DeviceID(rawValue: uuid(kind: 3, ordinal: ordinal))
    }

    func operation(_ ordinal: UInt32 = 1) -> OperationID {
        OperationID(rawValue: uuid(kind: 4, ordinal: ordinal))
    }

    func attempt(_ ordinal: UInt32 = 1) -> AttemptID {
        AttemptID(rawValue: uuid(kind: 5, ordinal: ordinal))
    }

    func request(_ ordinal: UInt32 = 1) -> RequestID {
        RequestID(rawValue: uuid(kind: 6, ordinal: ordinal))
    }

    func decision(_ ordinal: UInt32 = 1) -> DecisionID {
        DecisionID(rawValue: uuid(kind: 7, ordinal: ordinal))
    }

    func effect(_ ordinal: UInt32 = 1) -> EffectID {
        EffectID(rawValue: uuid(kind: 8, ordinal: ordinal))
    }

    func observation(_ ordinal: UInt32 = 1) -> ObservationID {
        ObservationID(rawValue: uuid(kind: 9, ordinal: ordinal))
    }

    private func uuid(kind: UInt8, ordinal: UInt32) -> UUID {
        let value = (UInt64(kind) << 32) | UInt64(ordinal)
        return UUID(uuid: (
            0xB5,
            0x57,
            namespace,
            0x00,
            0x00,
            0x00,
            0x40,
            0x00,
            0x80,
            0x00,
            UInt8(truncatingIfNeeded: value >> 40),
            UInt8(truncatingIfNeeded: value >> 32),
            UInt8(truncatingIfNeeded: value >> 24),
            UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 8),
            UInt8(truncatingIfNeeded: value)
        ))
    }
}

/// A test-only composition fixture. It has no service, filesystem, persistence, or device adapter.
struct DeterministicOperationFixture {
    let identifiers: DeterministicTestIdentifiers
    let clock: DeterministicTestClock
    let reducer: OperationReducer
    let scope: Scope
    let generations: ContextGenerations
    let plan: OperationPlan
    let initialSnapshot: OperationSnapshot
    let wallClock: Date

    init(namespace: UInt8 = 1) throws {
        let identifiers = DeterministicTestIdentifiers(namespace: namespace)
        let wallClock = Date(timeIntervalSince1970: 1_700_000_000 + TimeInterval(namespace))
        let clock = DeterministicTestClock(
            instant: MonotonicInstant(uptimeNanoseconds: 5_000_000_000 + UInt64(namespace))
        )
        let scope = try Scope(
            installationID: identifiers.installation(),
            accountID: identifiers.account(),
            deviceID: identifiers.device()
        )
        let generations = ContextGenerations(
            account: AccountGeneration(rawValue: 1),
            device: DeviceGeneration(rawValue: 1)
        )
        let operationID = identifiers.operation()
        let context = try FrozenContext(
            operationID: operationID,
            scope: scope,
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: generations,
            deadline: OperationDeadline(instant: wallClock.addingTimeInterval(120)),
            interactionPolicy: .foreground
        )
        let planDigest = try Self.digest(0x31)
        let version = OperationPlanVersion(revision: 1, digest: planDigest)
        let deadline = try MonotonicDeadline.after(nanoseconds: 60_000_000_000, using: clock)
        let plan = try OperationPlan(
            kind: .install,
            context: context,
            requestID: identifiers.request(),
            version: version,
            deadline: deadline
        )

        self.identifiers = identifiers
        self.clock = clock
        reducer = OperationReducer()
        self.scope = scope
        self.generations = generations
        self.plan = plan
        initialSnapshot = try OperationSnapshot(plan: plan, attemptID: identifiers.attempt())
        self.wallClock = wallClock
    }

    func event(_ snapshot: OperationSnapshot, _ payload: OperationEventPayload) -> OperationEvent {
        OperationEvent(
            operationID: snapshot.operationID,
            attemptID: snapshot.attemptID,
            expectedRevision: snapshot.revision,
            payload: payload
        )
    }

    func reduce(_ snapshot: OperationSnapshot, _ payload: OperationEventPayload) throws -> OperationSnapshot {
        try reducer.reduce(snapshot, event(snapshot, payload))
    }

    func transition(
        _ snapshot: OperationSnapshot,
        to state: OperationState,
        evidence: OperationTransitionEvidence
    ) throws -> OperationSnapshot {
        try reduce(snapshot, .transition(to: state, evidence: evidence))
    }

    func queuedSnapshot() throws -> OperationSnapshot {
        try transition(
            initialSnapshot,
            to: .queued,
            evidence: .planAdmitted(
                OperationPlanAdmissionEvidence(
                    requestID: plan.requestID,
                    version: plan.version,
                    disposition: .accepted,
                    at: clock.now()
                )
            )
        )
    }

    func runningSnapshot() throws -> OperationSnapshot {
        let queued = try queuedSnapshot()
        return try transition(
            queued,
            to: .running,
            evidence: .readiness(
                OperationReadinessEvidence(
                    dependencies: .satisfied,
                    conflictLock: .satisfied,
                    preconditions: .satisfied,
                    currentGenerations: generations,
                    at: clock.now()
                )
            )
        )
    }

    func decisionRequest(
        for snapshot: OperationSnapshot,
        ordinal: UInt32 = 1
    ) throws -> DecisionRequest {
        try DecisionRequest(
            id: identifiers.decision(ordinal),
            operationID: snapshot.operationID,
            attemptID: snapshot.attemptID,
            generations: snapshot.generations,
            deadline: plan.deadline,
            choices: [.approve, .cancelOperation]
        )
    }

    func effectIntent(
        for snapshot: OperationSnapshot,
        ordinal: UInt32 = 1,
        requiresObservation: Bool = true
    ) throws -> OperationEffectIntent {
        OperationEffectIntent(
            operationID: snapshot.operationID,
            effectID: identifiers.effect(ordinal),
            attemptID: snapshot.attemptID,
            planVersion: plan.version,
            kind: .deviceInstall,
            scope: snapshot.scope,
            generations: snapshot.generations,
            subjectIDs: [.device(identifiers.device())],
            desiredDigest: try Self.digest(0x41),
            deadline: plan.deadline,
            requiresObservation: requiresObservation
        )
    }

    func receipt(
        for snapshot: OperationSnapshot,
        intent: OperationEffectIntent,
        certainty: EffectCertainty = .confirmed
    ) -> EffectReceipt {
        EffectReceipt(
            operationID: snapshot.operationID,
            effectID: intent.effectID,
            scope: snapshot.scope,
            generations: snapshot.generations,
            subjectIDs: intent.subjectIDs,
            recordedAt: wallClock,
            certainty: certainty,
            evidence: RedactedEvidence(
                level: .serviceAcknowledged,
                expectedDigest: intent.desiredDigest
            )
        )
    }

    func observation(
        for snapshot: OperationSnapshot,
        intent: OperationEffectIntent,
        ordinal: UInt32 = 1
    ) -> Observation {
        Observation(
            id: identifiers.observation(ordinal),
            operationID: snapshot.operationID,
            effectID: intent.effectID,
            scope: snapshot.scope,
            generations: snapshot.generations,
            subjectIDs: intent.subjectIDs,
            observedAt: wallClock,
            evidence: RedactedEvidence(
                level: .independentlyObserved,
                expectedDigest: intent.desiredDigest,
                actualDigest: intent.desiredDigest
            )
        )
    }

    func commit(
        for snapshot: OperationSnapshot,
        observedEffectIDs: Set<EffectID> = []
    ) throws -> OperationCommitReceipt {
        OperationCommitReceipt(
            operationID: snapshot.operationID,
            attemptID: snapshot.attemptID,
            planVersion: plan.version,
            observedEffectIDs: observedEffectIDs,
            outcomeDigest: try Self.digest(0x51),
            committedAt: wallClock
        )
    }

    func failure(
        _ code: FailureCode,
        for snapshot: OperationSnapshot,
        certainty: EffectCertainty,
        domain: FailureDomain = .transport
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: .transferring,
                retry: certainty == .unknown ? .afterReconciliation : .safeRead,
                effectCertainty: certainty,
                recoveryAction: certainty == .unknown ? .reconcileEffect : .retrySafeRead
            ),
            operationID: snapshot.operationID,
            attemptID: snapshot.attemptID,
            scope: snapshot.scope
        )
    }

    static func digest(_ byte: UInt8) throws -> SHA256Digest {
        try SHA256Digest(hex: String(format: "%02x", byte) + String(repeating: "0", count: 62))
    }
}

enum OperationFaultCheckpoint: Hashable, Sendable {
    case beforeSend
    case afterSend
    case acknowledgement
    case save
    case cleanup
}

enum SyntheticOperationFault: Hashable, Sendable {
    case failure(Failure)
    case unknownOutcome
}

/// Immutable fault script with an in-memory visitation log; it never sleeps or performs I/O.
struct DeterministicFaultInjector {
    let faults: [OperationFaultCheckpoint: SyntheticOperationFault]
    private(set) var visited: [OperationFaultCheckpoint] = []

    mutating func visit(_ checkpoint: OperationFaultCheckpoint) -> SyntheticOperationFault? {
        visited.append(checkpoint)
        return faults[checkpoint]
    }
}

/// Records only synthetic effect submission attempts. It cannot contact a service or device.
struct SyntheticEffectProbe {
    private(set) var submittedEffectIDs: [EffectID] = []

    mutating func recordSubmission(_ intent: OperationEffectIntent) {
        submittedEffectIDs.append(intent.effectID)
    }
}

/// Cleanup failures are retained separately and cannot replace the operation's primary result.
struct SyntheticCleanupLedger {
    let primaryResult: Result<SHA256Digest, Failure>
    private(set) var cleanupFailures: [Failure] = []

    mutating func record(_ fault: SyntheticOperationFault?) {
        guard case .failure(let failure) = fault else { return }
        cleanupFailures.append(failure)
    }

    var reportedResult: Result<SHA256Digest, Failure> {
        primaryResult
    }
}
