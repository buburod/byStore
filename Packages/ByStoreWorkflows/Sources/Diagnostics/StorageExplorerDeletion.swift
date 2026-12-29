import ByStoreDomain
import Foundation

/// Coordinates a reviewed Explorer deletion using the file owner's protected-root and journal admission.
public struct StorageExplorerDeletion: Sendable {
    public enum TargetState: Sendable {
        case removable(ProtectedFileReference)
        case activeLease
        case secretRoot
        case storeRoot
        case unownedRoot
    }

    /// The owner keeps its scope, root and lease fences through lookup and retirement. The
    /// approved request comes from that owner's review, and retirement returns its journal outcome.
    public struct OwnerAdmission: Sendable {
        public let approvedRequest: MaintenanceRequest
        public let authority: StorageExplorerAndExport.Authority
        public let revision: DiagnosticRevision
        public let approvalWasConsumed: Bool
        fileprivate let lookup: @Sendable (UUID) async throws -> TargetState
        fileprivate let retire: @Sendable (MaintenanceActionID, ProtectedFileReference) async -> MaintenanceActionOutcome

        public init(
            approvedRequest: MaintenanceRequest,
            authority: StorageExplorerAndExport.Authority,
            revision: DiagnosticRevision,
            approvalWasConsumed: Bool,
            lookup: @escaping @Sendable (UUID) async throws -> TargetState,
            retire: @escaping @Sendable (MaintenanceActionID, ProtectedFileReference) async -> MaintenanceActionOutcome
        ) {
            self.approvedRequest = approvedRequest
            self.authority = authority
            self.revision = revision
            self.approvalWasConsumed = approvalWasConsumed
            self.lookup = lookup
            self.retire = retire
        }
    }

    public typealias WithOwnerAdmission = @Sendable (
        MaintenanceRequest, MaintenanceAuthorization,
        @Sendable (OwnerAdmission) async throws -> MaintenanceReceipt
    ) async throws -> MaintenanceReceipt

    private let withOwnerAdmission: WithOwnerAdmission
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date

    public init(withOwnerAdmission: @escaping WithOwnerAdmission, clock: any MonotonicClock,
                wallClock: @escaping @Sendable () -> Date = Date.init) {
        self.withOwnerAdmission = withOwnerAdmission
        self.clock = clock
        self.wallClock = wallClock
    }

    public func delete(_ request: MaintenanceRequest, authorization: MaintenanceAuthorization) async throws -> MaintenanceReceipt {
        guard request.actions.allSatisfy({ action in
            if case .deleteFile = action { return true }
            return false
        }) else {
            throw failure(.invalidInput, for: request)
        }
        try request.validate(currentScope: request.context.scope, currentGenerations: request.context.generations,
                             wallClockNow: wallClock())
        let receipt: MaintenanceReceipt
        do {
            receipt = try await withOwnerAdmission(request, authorization) { admission in
                try await deleteAdmitted(request, authorization: authorization, admission: admission)
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw failure(.unknownOutcome, for: request)
        }
        guard receipt.operation == request.operation, receipt.requestID == request.operation.requestID,
              receipt.scope == request.context.scope, receipt.generations == request.context.generations,
              let validated = try? MaintenanceReceipt(request: request, lastGoodRevision: receipt.lastGoodRevision,
                                                       results: receipt.results) else {
            throw failure(.unknownOutcome, for: request)
        }
        return validated
    }

    private func deleteAdmitted(_ request: MaintenanceRequest, authorization: MaintenanceAuthorization,
                                admission: OwnerAdmission) async throws -> MaintenanceReceipt {
        guard admission.approvedRequest == request, !admission.approvalWasConsumed,
              let fileScope = authorization.fileScope else {
            throw failure(.userRejected, for: request)
        }
        guard admission.revision == request.expectedRevision,
              admission.authority.configurationRevision == request.context.configurationRevision else {
            throw failure(.staleGeneration, for: request)
        }
        try authorization.validate(request, currentScope: admission.authority.scope,
            currentGenerations: admission.authority.generations, consumedDecisionIDs: [],
            wallClockNow: wallClock(), monotonicNow: clock.now())

        var results: [MaintenanceActionResult] = []
        var lastGood = request.expectedRevision
        var reconciliationNeeded = false
        for action in request.actions {
            let outcome: MaintenanceActionOutcome
            if reconciliationNeeded {
                outcome = .failed(failure(.unavailable, for: request))
            } else {
                outcome = await deleteOne(action, request: request, fileScope: fileScope,
                    decisionDeadline: authorization.decisionRequest.deadline, admission: admission)
            }
            switch outcome {
            case .committed(let effect, let revision):
                guard effect.operationID == request.operation.operationID, effect.scope == request.context.scope,
                      effect.generations == request.context.generations,
                      revision.rawValue > request.expectedRevision.rawValue else {
                    throw failure(.unknownOutcome, for: request)
                }
                if revision.rawValue > lastGood.rawValue { lastGood = revision }
            case .partial, .unknown:
                reconciliationNeeded = true
            case .failed:
                break
            }
            guard let result = try? MaintenanceActionResult(actionID: action.id, outcome: outcome) else {
                throw failure(.unknownOutcome, for: request)
            }
            results.append(result)
        }
        guard let receipt = try? MaintenanceReceipt(request: request, lastGoodRevision: lastGood, results: results) else {
            throw failure(.unknownOutcome, for: request)
        }
        return receipt
    }

    private func deleteOne(_ action: MaintenanceAction, request: MaintenanceRequest, fileScope: FileScope,
                           decisionDeadline: MonotonicDeadline, admission: OwnerAdmission) async -> MaintenanceActionOutcome {
        guard case .deleteFile(let actionID, let fileID, let revision, let rootID, let owner) = action else {
            return .failed(failure(.invalidInput, for: request))
        }
        do {
            try checkTime(request, fileScope: fileScope, decisionDeadline: decisionDeadline)
            let state = try await admission.lookup(fileID)
            try checkTime(request, fileScope: fileScope, decisionDeadline: decisionDeadline)
            switch state {
            case .activeLease:
                return .failed(failure(.unavailable, for: request))
            case .secretRoot, .storeRoot, .unownedRoot:
                return .failed(failure(.userRejected, for: request))
            case .removable(let file):
                guard file.id == fileID, file.revision == revision, file.rootID == rootID, file.owner == owner,
                      file.scope == request.context.scope, file.generations == request.context.generations else {
                    return .failed(failure(.staleGeneration, for: request))
                }
                return await admission.retire(actionID, file)
            }
        } catch is CancellationError {
            return .failed(failure(.cancelled, for: request))
        } catch let failure as Failure where failure.code != .unknownOutcome && failure.code != .partialEffect {
            // These are pre-dispatch errors. Attribute them to this request without borrowing an
            // identifier or effect certainty from an unrelated owner lookup.
            return .failed(self.failure(failure.code, for: request))
        } catch {
            return .failed(failure(.unavailable, for: request))
        }
    }

    private func checkTime(_ request: MaintenanceRequest, fileScope: FileScope,
                           decisionDeadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled, for: request) }
        let now = clock.now()
        guard !request.context.isExpired(at: wallClock()), !fileScope.deadline.isExpired(at: now),
              !decisionDeadline.isExpired(at: now) else { throw failure(.deadlineExceeded, for: request) }
    }

    private func failure(_ code: FailureCode, for request: MaintenanceRequest) -> Failure {
        let classification: FailureClassification
        switch code {
        case .cancelled, .deadlineExceeded, .staleGeneration:
            classification = .init(domain: code == .staleGeneration ? .authorization : .cancellation, code: code,
                phase: .validating, retry: .newAttempt, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
                recoveryAction: .startNewAttempt)
        case .unknownOutcome:
            classification = .init(domain: .persistence, code: code, phase: .observing, retry: .afterReconciliation,
                effectCertainty: .unknown, recoveryAction: .reconcileEffect)
        default:
            classification = .init(domain: .security, code: code, phase: .validating, retry: .never,
                effectCertainty: .unavailable, recoveryAction: .none)
        }
        return Failure(classification: classification, operationID: request.operation.operationID,
                       attemptID: request.operation.attemptID, scope: request.context.scope)
    }
}
