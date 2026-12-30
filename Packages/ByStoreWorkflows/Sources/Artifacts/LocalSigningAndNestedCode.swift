import ByStoreDomain

/// Admits one frozen M08 signing job to the contained engine and returns only
/// the locally verified output bound to that exact job and policy.
public struct LocalSigningAndNestedCode: Sendable {
    public typealias CurrentContext = @Sendable (OperationIdentity) async throws -> FrozenContext
    public typealias Sign = @Sendable (SigningPlan, StageLease, SigningLease, VerificationPolicy) async throws -> SigningArtifact

    private let clock: any MonotonicClock
    private let current: CurrentContext
    private let signContained: Sign

    public init(clock: any MonotonicClock, current: @escaping CurrentContext, sign: @escaping Sign) {
        self.clock = clock
        self.current = current
        signContained = sign
    }

    public func sign(_ plan: SigningPlan, stage: StageLease, identity: SigningLease,
                     policy: VerificationPolicy) async throws -> SigningArtifact {
        try await requireCurrent(plan, stage: stage, identity: identity)
        let output: SigningArtifact
        do {
            output = try await signContained(plan, stage, identity, policy)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw failure(.unknownOutcome, plan: plan, uncertain: true)
        }
        do {
            try await requireCurrent(plan, stage: stage, identity: identity)
        } catch {
            // The contained owner may have promoted the output before delivery lost
            // its authority. Keep its journal as the source for reconciliation.
            throw failure(.unknownOutcome, plan: plan, uncertain: true)
        }
        guard output.operation == plan.operation,
              output.parentArtifactID == plan.sourceArtifactID,
              output.inputManifestID == plan.manifestID,
              output.certificateID == plan.identitySelection.signingKey.certificateID,
              output.profileBindings == plan.profileBindings,
              output.signingPlanDigest == plan.artifactPlanDigest,
              let report = output.verificationReport,
              report.artifactID == output.artifact.id,
              report.manifestID == output.artifact.manifestID,
              report.policyRevision == policy.revision,
              report.requiredDimensions == policy.requiredDimensions,
              report.satisfiesPolicy, !report.hasFailure else {
            throw failure(.integrityFailure, plan: plan, uncertain: true)
        }
        return output
    }

    private func requireCurrent(_ plan: SigningPlan, stage: StageLease, identity: SigningLease) async throws {
        try plan.validate(stage: stage, identity: identity, at: clock.now())
        let state: FrozenContext
        do {
            state = try await current(plan.operation)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw failure(error is CancellationError ? .cancelled : .unavailable, plan: plan)
        }
        try plan.validate(stage: stage, identity: identity, at: clock.now())
        guard state == plan.context else { throw failure(.staleGeneration, plan: plan) }
    }

    private func failure(_ code: FailureCode, plan: SigningPlan, uncertain: Bool = false) -> Failure {
        Failure(classification: .init(domain: code == .cancelled ? .cancellation : .artifact, code: code, phase: .signed,
            retry: uncertain ? .afterReconciliation : .never,
            effectCertainty: uncertain ? .unknown : code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: uncertain ? .reconcileEffect : .none),
            operationID: plan.operation.operationID, attemptID: plan.operation.attemptID, scope: plan.context.scope)
    }
}
