import ByStoreDomain

/// Keeps the self-update journal linked to the protected identity material and original
/// artifact. The existing journal owner persists these bindings with admission. Neither
/// the bindings nor a journal snapshot reissue the signing lease after restart.
public struct EmbeddedIdentityConvention: Sendable {
    private let imports: any IdentityImportPort
    private let clock: any MonotonicClock

    public init(imports: any IdentityImportPort, clock: any MonotonicClock) {
        self.imports = imports
        self.clock = clock
    }

    public func retainForSelfUpdate(
        plan: OperationPlan, operation: OperationIdentity, signing: SigningLease,
        key: RecoveryResource, original: ArtifactLease, payload: RecoveryResource
    ) throws -> JournalRecoveryMetadata {
        let context = plan.context
        let now = clock.now()
        if Task.isCancelled {
            throw Self.failure(.cancelled, operation: operation, scope: context.scope)
        }
        guard !plan.deadline.isExpired(at: now) else {
            throw Self.failure(.deadlineExceeded, operation: operation, scope: context.scope)
        }
        guard plan.kind == .selfUpdate, plan.operationID == operation.operationID,
              plan.parentOperationID == operation.parentOperationID, plan.requestID == operation.requestID else {
            throw Self.failure(.invalidInput, operation: operation, scope: context.scope)
        }
        try signing.validate(selection: signing.selection, operation: operation, context: context, at: now)
        try original.validate(operation: operation, scope: context.scope, generations: context.generations, at: now)
        guard case .vault(let protectedKey, _) = key.reference,
              protectedKey == signing.keyReference,
              payload.key.partition.family == .artifactFiles,
              case .file(let file) = payload.reference,
              file.id == original.artifact.storageReferenceID,
              file.digest == original.artifact.id.digest.digest,
              file.byteCount == original.artifact.byteCount,
              file.scope == original.scope, file.generations == original.generations else {
            throw Self.failure(.staleGeneration, operation: operation, scope: context.scope)
        }
        return try JournalRecoveryMetadata(operationResources: .replace([key, payload]))
    }

    /// Invoked only for an explicitly selected recovery file. M06 verifies the encrypted
    /// candidate, obtains fresh operation-specific consent and owns commit and reconciliation.
    public func reimport(_ input: ProtectedIdentityInput, interaction: InteractionPolicy) async -> P12IdentityImportOutcome {
        guard interaction == .foreground, input.password != nil else {
            return .rejected(Self.failure(.userRejected, operation: input.operation, scope: input.scope))
        }
        return await P12IdentityImport(identities: EncryptedRecoveryPort(base: imports, clock: clock), clock: clock)
            .run(input, interaction: interaction)
    }

    private struct EncryptedRecoveryPort: IdentityImportPort {
        let base: any IdentityImportPort
        let clock: any MonotonicClock

        func importCandidate(_ input: ProtectedIdentityInput) async throws -> IdentityCandidate {
            let candidate = try await base.importCandidate(input)
            try input.validate(at: clock.now())
            guard candidate.operation == input.operation, candidate.scope == input.scope,
                  candidate.generations == input.generations else {
                throw EmbeddedIdentityConvention.failure(.staleGeneration, operation: input.operation, scope: input.scope)
            }
            // M06 records these risks after scanning the exact bytes and checking a present MAC.
            // The general P12 import remains able to present its separately approved legacy warnings.
            let unprotected: Set<IdentityImportRisk> = [.missingMacData, .plaintextKeyBag, .emptyPassword]
            guard let evidence = candidate.importEvidence, evidence.risks.isDisjoint(with: unprotected) else {
                throw EmbeddedIdentityConvention.failure(.userRejected, operation: input.operation, scope: input.scope)
            }
            return candidate
        }

        func commitPKCS12Candidate(_ candidate: IdentityCandidate, interaction: InteractionPolicy) async throws -> IdentityID {
            try await base.commitPKCS12Candidate(candidate, interaction: interaction)
        }
    }

    private static func failure(_ code: FailureCode, operation: OperationIdentity, scope: Scope) -> Failure {
        Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .security,
            code: code, phase: .validating, retry: .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }
}
