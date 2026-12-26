import ByStoreDomain
import Foundation

/// Coordinates the existing M06 write and historical read. Material remains under M06/M17.
/// Historical metadata carries no signer, session or export authority.
public struct SigningIdentityPersistence: Sendable {
    public struct Write: Sendable, CustomDebugStringConvertible {
        public let binding: IdentityKeyBindingRecord
        public let batchID: UUID
        public let operation: OperationIdentity
        public let expectedStoreRevision: StoreRevision
        public let expectedIdentityRevision: IdentityRevision?
        public let deadline: MonotonicDeadline

        public init(binding: IdentityKeyBindingRecord, batchID: UUID, operation: OperationIdentity,
                    expectedStoreRevision: StoreRevision, expectedIdentityRevision: IdentityRevision?,
                    deadline: MonotonicDeadline) {
            self.binding = binding
            self.batchID = batchID
            self.operation = operation
            self.expectedStoreRevision = expectedStoreRevision
            self.expectedIdentityRevision = expectedIdentityRevision
            self.deadline = deadline
        }

        public var debugDescription: String { "SigningIdentityPersistence.Write(<redacted>)" }
    }

    /// The exact planned publication remains identifiable even when the owner receipt is lost.
    public struct Attempt: Hashable, Sendable, CustomDebugStringConvertible {
        public let batchID: UUID
        public let operation: OperationIdentity
        public let expectedStoreRevision: StoreRevision
        public let plannedIdentity: IdentityReference

        public var debugDescription: String { "SigningIdentityPersistence.Attempt(<redacted>)" }
    }

    public enum WriteResult: Hashable, Sendable, CustomDebugStringConvertible {
        case committed(IdentityReference)
        case refused(Failure)
        case reconciliationRequired(Attempt, Failure)

        public var debugDescription: String {
            switch self {
            case .committed: "SigningIdentityPersistence.WriteResult(committed)"
            case .refused(let failure): "SigningIdentityPersistence.WriteResult(refused, \(failure))"
            case .reconciliationRequired(_, let failure): "SigningIdentityPersistence.WriteResult(reconciliationRequired, \(failure))"
            }
        }
    }

    public struct Retained: Hashable, Sendable, CustomDebugStringConvertible {
        public let reference: IdentityReference
        public let metadata: IdentityReport

        public var debugDescription: String { "SigningIdentityPersistence.Retained(<redacted>)" }
    }

    public typealias SaveBinding = @Sendable (IdentityKeyBindingRecord, UUID, OperationIdentity, StoreRevision,
                                               IdentityRevision?, MonotonicDeadline) async throws -> CommitReceipt
    public typealias Inspect = @Sendable (IdentityReference) async throws -> IdentityReport

    private let saveBinding: SaveBinding
    private let inspect: Inspect
    private let clock: any MonotonicClock

    public init(saveBinding: @escaping SaveBinding, inspect: @escaping Inspect, clock: any MonotonicClock) {
        self.saveBinding = saveBinding
        self.inspect = inspect
        self.clock = clock
    }

    /// Use the M06 revision-checked owner save. The result is a durable reference only.
    public func persist(_ write: Write) async -> WriteResult {
        let report = write.binding.identity
        let expected = write.expectedStoreRevision
        let planned: IdentityReference
        let next: StoreRevision
        do {
            try check(operation: write.operation, scope: report.scope, deadline: write.deadline)
            guard expected.scope == report.scope, expected.generations == report.generations else {
                throw failure(.staleGeneration, operation: write.operation, scope: report.scope)
            }
            guard write.batchID != Self.zeroUUID, report.lifecycleStatus != .deleted else {
                throw failure(.invalidInput, operation: write.operation, scope: report.scope)
            }
            if let prior = write.expectedIdentityRevision {
                let (revision, overflow) = prior.rawValue.addingReportingOverflow(1)
                guard !overflow, revision == report.revision.rawValue else {
                    throw failure(.staleGeneration, operation: write.operation, scope: report.scope)
                }
            }
            next = try expected.successor()
            let (inventoryValue, overflow) = next.value.addingReportingOverflow(1)
            guard !overflow else { throw failure(.invalidInput, operation: write.operation, scope: report.scope) }
            planned = try IdentityReference(identityID: report.identityID, scope: report.scope, generations: report.generations,
                inventoryRevision: IdentityInventoryRevision(rawValue: inventoryValue), identityRevision: report.revision)
        } catch {
            return .refused((error as? Failure) ?? failure(.invalidInput, operation: write.operation, scope: report.scope))
        }
        let attempt = Attempt(batchID: write.batchID, operation: write.operation,
                              expectedStoreRevision: expected, plannedIdentity: planned)
        let uncertain = failure(.unknownOutcome, operation: write.operation, scope: report.scope)
        do {
            let receipt = try await saveBinding(write.binding, write.batchID, write.operation, expected,
                                                write.expectedIdentityRevision, write.deadline)
            guard receipt.batchID == attempt.batchID, receipt.expectedRevision == expected else {
                return .reconciliationRequired(attempt, uncertain)
            }
            switch receipt.disposition {
            case .committed where receipt.resultingRevision == next:
                // A durable acknowledgment survives late cancellation or expiry.
                return .committed(planned)
            case .committed:
                return .reconciliationRequired(attempt, uncertain)
            case .unknown(let primary):
                return .reconciliationRequired(attempt, matches(primary, operation: write.operation, scope: report.scope)
                                               ? primary : uncertain)
            }
        } catch {
            guard let primary = error as? Failure,
                  matches(primary, operation: write.operation, scope: report.scope),
                  primary.effectCertainty != .confirmed else { return .reconciliationRequired(attempt, uncertain) }
            if primary.effectCertainty == .unknown || primary.effectCertainty == .partial {
                return .reconciliationRequired(attempt, primary)
            }
            if primary.code == .unknownOutcome || primary.code == .partialEffect {
                return .reconciliationRequired(attempt, uncertain)
            }
            return .refused(primary)
        }
    }

    /// Read the exact owner-authorized historical partition. Current authentication is a
    /// separate observation. A prior generation remains readable only as retained metadata.
    public func readRetained(
        _ reference: IdentityReference, scope: Scope, historicalGenerations: ContextGenerations,
        operation: OperationIdentity, deadline: MonotonicDeadline
    ) async throws -> Retained {
        try check(operation: operation, scope: scope, deadline: deadline)
        guard reference.scope == scope, reference.generations == historicalGenerations else {
            throw failure(.staleGeneration, operation: operation, scope: scope)
        }
        let report: IdentityReport
        do {
            report = try await inspect(reference)
        } catch let primary as Failure {
            guard matches(primary, operation: operation, scope: scope) else {
                throw failure(.staleGeneration, operation: operation, scope: scope)
            }
            throw Failure(classification: primary.classification, operationID: operation.operationID,
                          attemptID: operation.attemptID, scope: scope, backendCode: primary.backendCode)
        } catch {
            throw failure(error is CancellationError ? .cancelled : .persistenceFailure, operation: operation, scope: scope)
        }
        try check(operation: operation, scope: scope, deadline: deadline)
        guard report.identityID == reference.identityID, report.revision == reference.identityRevision,
              report.scope == scope, report.generations == historicalGenerations else {
            throw failure(.staleGeneration, operation: operation, scope: scope)
        }
        guard report.keyAvailability == .unknown, report.keyCorrespondence == .unknown,
              report.lifecycleStatus != .active, report.lifecycleStatus != .retainedLocalOnly else {
            throw failure(.integrityFailure, operation: operation, scope: scope)
        }
        return Retained(reference: reference, metadata: report)
    }

    /// Retained selection supplies the historical subject. CertificateReuse alone establishes
    /// present authority and checks the corresponding protected material before issuing a lease.
    public func revalidate(
        _ retained: Retained, using request: CertificateReuse.Request, owner: CertificateReuse
    ) async throws -> CertificateReuse.Revalidated {
        guard retained.reference == request.retained, retained.metadata.signingKey == request.signingKey else {
            throw failure(.staleGeneration, operation: request.operation, scope: request.owner.scope)
        }
        return try await owner.resolve(request)
    }

    private func check(operation: OperationIdentity, scope: Scope, deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled, operation: operation, scope: scope) }
        guard !deadline.isExpired(at: clock.now()) else {
            throw failure(.deadlineExceeded, operation: operation, scope: scope)
        }
    }

    private func matches(_ primary: Failure, operation: OperationIdentity, scope: Scope) -> Bool {
        (primary.operationID == nil || primary.operationID == operation.operationID)
            && (primary.attemptID == nil || primary.attemptID == operation.attemptID)
            && (primary.scope == nil || primary.scope == scope)
    }

    private func failure(_ code: FailureCode, operation: OperationIdentity, scope: Scope) -> Failure {
        let uncertain = code == .unknownOutcome
        return Failure(classification: .init(domain: code == .cancelled ? .cancellation : .persistence,
            code: code, phase: uncertain ? .committing : .validating,
            retry: uncertain ? .afterReconciliation : .never, effectCertainty: uncertain ? .unknown : code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: uncertain ? .reconcileEffect : .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }

    private static let zeroUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
}
