import ByStoreDomain
import Foundation

/// A proposal for one export. The M10 owner must independently admit the recipient and
/// issue the approved lease. The request ID is carried in both the operation and the handoff.
public struct PairingExportCallbackRequest: Hashable, Sendable, CustomDebugStringConvertible {
    public let record: PairingRecordRef
    public let context: DeviceRequestContext
    public let protection: ExportProtection
    public let nonce: RequestID

    public init(record: PairingRecordRef, context: DeviceRequestContext, protection: ExportProtection, nonce: RequestID) {
        self.record = record
        self.context = context
        self.protection = protection
        self.nonce = nonce
    }

    public var debugDescription: String { "PairingExportCallbackRequest(<redacted>)" }
}

public struct PairingExportCallbackPreparation: Sendable, CustomDebugStringConvertible {
    public let request: PairingExportCallbackRequest
    public let decision: DecisionRequest
    public let answer: DecisionAnswer
    public let lease: ExportLease

    public init(request: PairingExportCallbackRequest, decision: DecisionRequest, answer: DecisionAnswer, lease: ExportLease) {
        self.request = request
        self.decision = decision
        self.answer = answer
        self.lease = lease
    }

    public var debugDescription: String { "PairingExportCallbackPreparation(<redacted>)" }
}

public struct PairingExportCallbackReceipt: Sendable, CustomDebugStringConvertible {
    public let id: UUID
    public let request: PairingExportCallbackRequest
    public let consentID: DecisionID
    public let leaseID: UUID

    public init(id: UUID, request: PairingExportCallbackRequest, consentID: DecisionID, leaseID: UUID) {
        self.id = id
        self.request = request
        self.consentID = consentID
        self.leaseID = leaseID
    }

    public var debugDescription: String { "PairingExportCallbackReceipt(<redacted>)" }
}

public struct PairingExportCallbackCorrelation: Hashable, Sendable, CustomDebugStringConvertible {
    public let nonce: RequestID
    fileprivate let request: PairingExportCallbackRequest

    /// A reply can corroborate an existing attempt. The protected owner still decides its outcome.
    public func matches(_ received: RequestID, for pending: PairingExportCallbackRequest) -> Bool {
        received == nonce && pending == request
    }

    public var debugDescription: String { "PairingExportCallbackCorrelation(<redacted>)" }
}

public enum PairingExportCallbackOutcome: Sendable, CustomDebugStringConvertible {
    case confirmed(PairingExportCallbackCorrelation)
    case refused(Failure)
    case reconciliationRequired(PairingExportCallbackCorrelation, primary: Failure, cleanup: Failure?)

    public var debugDescription: String {
        switch self {
        case .confirmed: "PairingExportCallbackOutcome(confirmed)"
        case .refused(let failure): "PairingExportCallbackOutcome(refused, \(failure))"
        case .reconciliationRequired(_, let primary, _): "PairingExportCallbackOutcome(reconciliationRequired, \(primary))"
        }
    }
}

/// A scoped coordinator over M10's record/export authority and the M17 protected lease.
/// Preparation independently attests the recipient, presents exact foreground consent and
/// reserves the BSTX pairing output for the original attempt. Handoff revalidates the live
/// binding, consumes the exact pending approval and lease, and retains the original hold if
/// delivery is uncertain.
public struct PairingExportCallback: Sendable {
    public typealias Prepare = @Sendable (PairingExportCallbackRequest) async throws -> PairingExportCallbackPreparation
    public typealias Handoff = @Sendable (PairingExportCallbackPreparation) async throws -> PairingExportCallbackReceipt
    public typealias RevokeUnused = @Sendable (PairingExportCallbackPreparation) async throws -> Void

    private let prepare: Prepare
    private let handoff: Handoff
    private let revokeUnused: RevokeUnused
    private let clock: any MonotonicClock

    public init(prepare: @escaping Prepare, handoff: @escaping Handoff, revokeUnused: @escaping RevokeUnused,
                clock: any MonotonicClock) {
        self.prepare = prepare
        self.handoff = handoff
        self.revokeUnused = revokeUnused
        self.clock = clock
    }

    public func run(_ request: PairingExportCallbackRequest) async -> PairingExportCallbackOutcome {
        let context = request.context
        let correlation = PairingExportCallbackCorrelation(nonce: request.nonce, request: request)
        do {
            try validate(request)
        } catch {
            return .refused((error as? Failure) ?? failure(.invalidInput, context))
        }

        let prepared: PairingExportCallbackPreparation
        do {
            prepared = try await prepare(request)
        } catch {
            return outcomeAfterOwnerCall(error, correlation: correlation, context: context)
        }

        guard prepared.request == request, isExactLease(prepared.lease, for: request) else {
            // A mismatched lease cannot establish absence of the requested stage or be revoked here.
            return .reconciliationRequired(correlation, primary: failure(.unknownOutcome, context), cleanup: nil)
        }
        do {
            try validate(request)
            try validateConsent(prepared)
            try prepared.lease.validate(owner: .pairing, protection: request.protection, handoffID: request.nonce.rawValue,
                                        operation: context.operation, scope: context.scope, generations: context.generations,
                                        at: clock.now())
        } catch {
            let primary = (error as? Failure) ?? failure(.staleGeneration, context)
            let revoke = revokeUnused
            do {
                try await Task.detached { try await revoke(prepared) }.value
                return .refused(primary)
            } catch {
                return .reconciliationRequired(correlation, primary: primary, cleanup: attributedFailure(error, context))
            }
        }

        do {
            let receipt = try await handoff(prepared)
            guard receipt.id != Self.zeroUUID, receipt.request == request,
                  receipt.consentID == prepared.decision.id, receipt.leaseID == prepared.lease.id else {
                return .reconciliationRequired(correlation, primary: failure(.unknownOutcome, context), cleanup: nil)
            }
            return .confirmed(correlation)
        } catch {
            // Dispatch and cleanup now belong to the owner. Never revoke an uncertain handoff.
            return outcomeAfterOwnerCall(error, correlation: correlation, context: context)
        }
    }

    private func validate(_ request: PairingExportCallbackRequest) throws {
        let context = request.context
        let record = request.record
        try context.validate(currentScope: record.scope, currentGenerations: record.generations, at: clock.now(),
                             expectedDevice: record.peer.deviceID)
        try record.validate(expectedDevice: record.peer.deviceID, currentScope: context.scope, currentGenerations: context.generations)
        let protection = request.protection
        let scopeKind = try? SettingScope(identity: context.scope).kind
        let generations = context.generations
        guard context.operation.requestID == request.nonce, request.nonce.rawValue != Self.zeroUUID,
              scopeKind == .device, generations.device != nil, generations.pairing != nil,
              generations.account == nil, generations.team == nil, generations.session == nil, record.status != .invalid,
              protection.owner == .pairing, protection.purpose == .pairingExport, protection.format == .pairingRecord,
              protection.mode == .encrypted, protection.requiresPassphrase, protection.passphrase != nil,
              protection.recipientID != Self.zeroUUID else { throw failure(.invalidInput, context) }
        try protection.validate(operation: context.operation, scope: context.scope, generations: context.generations, at: clock.now())
    }

    private func validateConsent(_ prepared: PairingExportCallbackPreparation) throws {
        let context = prepared.request.context
        let decision = prepared.decision
        guard decision.id.rawValue != Self.zeroUUID, decision.deadline == context.deadline else {
            throw failure(.staleGeneration, context)
        }
        let binding = DecisionValidationContext(operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, generations: context.generations)
        let choice: DecisionChoice
        do { choice = try decision.validate(prepared.answer, in: binding, at: clock.now()) }
        catch { throw failure(.staleGeneration, context) }
        guard choice == .approve else { throw failure(.userRejected, context) }
    }

    private func isExactLease(_ lease: ExportLease, for request: PairingExportCallbackRequest) -> Bool {
        let protection = request.protection
        let context = request.context
        return lease.owner == .pairing && lease.purpose == .pairingExport && lease.format == .pairingRecord
            && lease.mode == .encrypted && lease.requiresPassphrase
            && lease.handoffID == request.nonce.rawValue && lease.operation == context.operation
            && lease.scope == context.scope && lease.generations == context.generations
            && lease.destination == protection.destination && lease.recipientID == protection.recipientID
            && lease.deadline.instant <= context.deadline.instant && lease.id != Self.zeroUUID
            && lease.stagedOutputID != Self.zeroUUID && lease.rootID != Self.zeroUUID
    }

    private func outcomeAfterOwnerCall(_ error: Error, correlation: PairingExportCallbackCorrelation,
                                       context: DeviceRequestContext) -> PairingExportCallbackOutcome {
        let primary = attributedFailure(error, context)
        if primary.effectCertainty == .unknown || primary.effectCertainty == .partial {
            return .reconciliationRequired(correlation, primary: primary, cleanup: nil)
        }
        return .refused(primary)
    }

    private func attributedFailure(_ error: Error, _ context: DeviceRequestContext) -> Failure {
        guard let primary = error as? Failure, primary.operationID == context.operation.operationID,
              primary.attemptID == context.operation.attemptID, primary.scope == context.scope,
              primary.effectCertainty != .confirmed else { return failure(.unknownOutcome, context) }
        if (primary.code == .unknownOutcome || primary.code == .partialEffect)
            && primary.effectCertainty != .unknown && primary.effectCertainty != .partial {
            return failure(.unknownOutcome, context)
        }
        return primary
    }

    private func failure(_ code: FailureCode, _ context: DeviceRequestContext) -> Failure {
        let unknown = code == .unknownOutcome
        return Failure(classification: .init(domain: .device, code: code, phase: unknown ? .committing : .validating,
            retry: unknown ? .afterReconciliation : .never, effectCertainty: unknown ? .unknown : .unavailable,
            recoveryAction: unknown ? .reconcileEffect : .none),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }

    private static let zeroUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
}
