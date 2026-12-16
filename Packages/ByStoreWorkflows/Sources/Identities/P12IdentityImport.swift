import ByStoreDomain

/// A terminal observation. A reconciliation result never authorizes another import.
public enum P12IdentityImportOutcome: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case imported(IdentityID)
    case rejected(Failure)
    case reconciliationRequired(Failure)

    public var description: String {
        switch self {
        case .imported: "P12IdentityImportOutcome(imported)"
        case .rejected(let failure): "P12IdentityImportOutcome(rejected, \(failure))"
        case .reconciliationRequired(let failure): "P12IdentityImportOutcome(reconciliationRequired, \(failure))"
        }
    }

    public var debugDescription: String { description }
}

/// Coordinates one protected import. M06 alone validates and consumes consent and publishes
/// identity state. M17 owns staged resources until M06's durable lifecycle permits cleanup.
public struct P12IdentityImport: Sendable {
    private let identities: any IdentityImportPort
    private let clock: any MonotonicClock

    public init(identities: any IdentityImportPort, clock: any MonotonicClock) {
        self.identities = identities
        self.clock = clock
    }

    public func run(_ input: ProtectedIdentityInput, interaction: InteractionPolicy) async -> P12IdentityImportOutcome {
        var submitted = false
        do {
            try input.validate(at: clock.now())
            let candidate = try await identities.importCandidate(input)
            try input.validate(at: clock.now())
            guard candidate.operation == input.operation, candidate.scope == input.scope,
                  candidate.generations == input.generations, candidate.origin == .imported,
                  candidate.deadline.instant <= input.deadline.instant, candidate.importEvidence != nil,
                  candidate.stagedCertificateMaterial != nil else {
                throw failure(.staleGeneration, input: input)
            }
            try candidate.validate(at: clock.now())
            submitted = true
            let identity = try await identities.commitPKCS12Candidate(candidate, interaction: interaction)
            // A confirmed commit remains confirmed even if cancellation arrives after the return.
            return .imported(identity)
        } catch {
            let primary = (error as? Failure) ?? failure(error is CancellationError ? .cancelled : .backendFailure, input: input)
            if primary.code == .unknownOutcome || primary.code == .partialEffect
                || primary.effectCertainty == .unknown || primary.effectCertainty == .partial
                || (submitted && !(error is Failure)) {
                let reconciliation = Failure(
                    classification: FailureClassification(domain: primary.domain, code: .unknownOutcome,
                        phase: .committing, retry: .afterReconciliation, effectCertainty: .unknown,
                        recoveryAction: .reconcileEffect),
                    operationID: input.operation.operationID, attemptID: input.operation.attemptID, scope: input.scope
                )
                return .reconciliationRequired(reconciliation)
            }
            return .rejected(primary)
        }
    }

    private func failure(_ code: FailureCode, input: ProtectedIdentityInput) -> Failure {
        Failure(classification: FailureClassification(
            domain: code == .cancelled ? .cancellation : .application, code: code, phase: .validating,
            retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none
        ), operationID: input.operation.operationID, attemptID: input.operation.attemptID, scope: input.scope)
    }
}
