import Foundation

public enum EvidenceLevel: String, Hashable, Codable, Sendable {
    case claim
    case serviceAcknowledged
    case independentlyObserved
    case cryptographicallyVerified
}

public enum EffectCertainty: String, Hashable, Codable, Sendable {
    case confirmed
    case partial
    case unknown
    case unavailable
    case cancelled
}

/// Evidence contains bounded metadata only: no raw response, credential, key, or diagnostic text.
public struct RedactedEvidence: Hashable, Codable, Sendable {
    public let level: EvidenceLevel
    public let expectedDigest: SHA256Digest?
    public let actualDigest: SHA256Digest?
    public let backendCode: Int?

    public init(
        level: EvidenceLevel,
        expectedDigest: SHA256Digest? = nil,
        actualDigest: SHA256Digest? = nil,
        backendCode: Int? = nil
    ) {
        self.level = level
        self.expectedDigest = expectedDigest
        self.actualDigest = actualDigest
        self.backendCode = backendCode
    }
}

public enum EvidenceSubjectID: Hashable, Codable, Sendable {
    case account(AccountID)
    case team(AccountTeamKey)
    case accountTeamResource(AccountTeamResourceKey)
    case device(DeviceID)
    case installedApplication(InstalledApplicationKey)
    case sourceApplication(SourceApplicationKey)
    case certificate(CertificateID)
    case profile(ProfileID)
    case artifact(ArtifactID)
    case operation(OperationID)
}

public struct Observation: Hashable, Codable, Sendable {
    public let id: ObservationID
    public let operationID: OperationID
    public let effectID: EffectID?
    public let scope: Scope
    public let generations: ContextGenerations
    public let serviceGeneration: ServiceGenerationReference?
    public let subjectIDs: [EvidenceSubjectID]
    public let observedAt: Date
    public let evidence: RedactedEvidence

    public init(
        id: ObservationID,
        operationID: OperationID,
        effectID: EffectID? = nil,
        scope: Scope,
        generations: ContextGenerations,
        serviceGeneration: ServiceGenerationReference? = nil,
        subjectIDs: [EvidenceSubjectID],
        observedAt: Date,
        evidence: RedactedEvidence
    ) {
        self.id = id
        self.operationID = operationID
        self.effectID = effectID
        self.scope = scope
        self.generations = generations
        self.serviceGeneration = serviceGeneration
        self.subjectIDs = subjectIDs
        self.observedAt = observedAt
        self.evidence = evidence
    }
}

public struct EffectReceipt: Hashable, Codable, Sendable {
    public let operationID: OperationID
    public let effectID: EffectID
    public let scope: Scope
    public let generations: ContextGenerations
    public let serviceGeneration: ServiceGenerationReference?
    public let subjectIDs: [EvidenceSubjectID]
    public let recordedAt: Date
    public let certainty: EffectCertainty
    public let evidence: RedactedEvidence

    public init(
        operationID: OperationID,
        effectID: EffectID,
        scope: Scope,
        generations: ContextGenerations,
        serviceGeneration: ServiceGenerationReference? = nil,
        subjectIDs: [EvidenceSubjectID],
        recordedAt: Date,
        certainty: EffectCertainty,
        evidence: RedactedEvidence
    ) {
        self.operationID = operationID
        self.effectID = effectID
        self.scope = scope
        self.generations = generations
        self.serviceGeneration = serviceGeneration
        self.subjectIDs = subjectIDs
        self.recordedAt = recordedAt
        self.certainty = certainty
        self.evidence = evidence
    }
}

