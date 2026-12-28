/// Transient, non-secret decision rendezvous shared by account and device workflows.
/// Implementations bind the wait to the request's monotonic deadline and foreground interaction policy.
/// The requesting owner validates and atomically consumes the answer against its live attempt after this call.
public protocol DecisionPort: Sendable {
    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer
    /// Presents the exact selected account and independent sign-out choices.
    func request(_ prompt: AccountLogoutConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer
    /// Carries M04's exact transient operator disclosure through the same rendezvous.
    func request(_ prompt: ProviderConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer
    /// Presents the exact provider reset and the independent ADI and header choices.
    func request(_ prompt: ADIResetConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer
    /// Carries M06's exact PKCS#12 legacy-risk set through the same rendezvous.
    func request(_ prompt: IdentityImportRiskPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer
    /// M06's exact protected-export disclosure. Adapters unable to present it must fail closed.
    func request(_ prompt: IdentityExportConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer
    /// A key-copy disclosure cannot be satisfied by an identity-export decision.
    func request(_ prompt: IdentityKeyCopyConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer
    /// Presents the exact M06 revocation subject and verified Portal binding.
    func request(_ prompt: IdentityCertificateRevocationPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer
    /// Separate disclosure for changing the persisted key policy.
    func request(_ prompt: IdentityExportabilityConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer
    /// Explicit local record removal against one installed-record revision.
    func request(_ prompt: ForgetRecordPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer
}

public extension DecisionPort {
    func request(_ prompt: ForgetRecordPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        throw prompt.intent.failure(.unavailable)
    }

    func request(_ prompt: ADIResetConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        throw prompt.reset.failure(.unavailable)
    }

    func request(_ prompt: AccountLogoutConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        throw Failure(classification: FailureClassification(domain: .userInteraction, code: .unavailable,
            phase: .awaitingDecision, retry: .userAction, effectCertainty: .unavailable, recoveryAction: .none),
            operationID: prompt.request.operationID, attemptID: prompt.request.attemptID)
    }

    func request(_ prompt: IdentityCertificateRevocationPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        throw Failure(classification: FailureClassification(domain: .userInteraction, code: .unavailable,
            phase: .awaitingDecision, retry: .userAction, effectCertainty: .unavailable, recoveryAction: .none),
            operationID: prompt.request.operationID, attemptID: prompt.request.attemptID)
    }

    func request(_ prompt: IdentityKeyCopyConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        throw Failure(classification: FailureClassification(domain: .userInteraction, code: .unavailable,
            phase: .awaitingDecision, retry: .userAction, effectCertainty: .unavailable, recoveryAction: .none),
            operationID: prompt.request.operationID, attemptID: prompt.request.attemptID)
    }

    func request(_ prompt: IdentityExportabilityConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        throw Failure(classification: FailureClassification(domain: .userInteraction, code: .unavailable,
            phase: .awaitingDecision, retry: .userAction, effectCertainty: .unavailable, recoveryAction: .none),
            operationID: prompt.request.operationID, attemptID: prompt.request.attemptID)
    }

    func request(_ prompt: IdentityExportConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        throw Failure(classification: FailureClassification(domain: .userInteraction, code: .unavailable,
            phase: .awaitingDecision, retry: .userAction, effectCertainty: .unavailable, recoveryAction: .none),
            operationID: prompt.request.operationID, attemptID: prompt.request.attemptID)
    }
    /// A legacy or headless adapter must not silently drop required disclosure content.
    func request(_ prompt: ProviderConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        throw Failure(
            classification: FailureClassification(
                domain: .userInteraction, code: .unavailable, phase: .awaitingDecision,
                retry: .userAction, effectCertainty: .unavailable, recoveryAction: .none
            ),
            operationID: prompt.request.operationID, attemptID: prompt.request.attemptID
        )
    }

    /// Existing adapters fail closed until they can present every import risk explicitly.
    func request(_ prompt: IdentityImportRiskPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        throw Failure(
            classification: FailureClassification(
                domain: .userInteraction, code: .unavailable, phase: .awaitingDecision,
                retry: .userAction, effectCertainty: .unavailable, recoveryAction: .none
            ),
            operationID: prompt.request.operationID, attemptID: prompt.request.attemptID
        )
    }
}
