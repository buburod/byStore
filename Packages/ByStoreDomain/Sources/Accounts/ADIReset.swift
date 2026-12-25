import Foundation

/// A scope-bound reset with independent retention choices. The saved configuration revision
/// and M04 provider generation are different authorities.
public struct ADIResetRequest: Hashable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let provider: ProviderScope
    public let expectedStateRevision: ProviderStateRevision
    public let mode: AnisetteProviderMode
    public let retention: ADIRetention
    public let headers: ScopedMaterialRetention
    public let settingsScope: SettingScope?
    public let settingsID: ConfigSnapshotID?
    public let context: FrozenContext
    public let operation: OperationIdentity
    private let deadlineUptime: UInt64

    public var deadline: MonotonicDeadline {
        MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: deadlineUptime))
    }

    public init(
        provider: ProviderScope, expectedStateRevision: ProviderStateRevision, mode: AnisetteProviderMode,
        retention: ADIRetention, headers: ScopedMaterialRetention, settingsScope: SettingScope?,
        settingsID: ConfigSnapshotID?, context: FrozenContext, operation: OperationIdentity,
        deadline: MonotonicDeadline
    ) throws {
        self.provider = provider
        self.expectedStateRevision = expectedStateRevision
        self.mode = mode
        self.retention = retention
        self.headers = headers
        self.settingsScope = settingsScope
        self.settingsID = settingsID
        self.context = context
        self.operation = operation
        deadlineUptime = deadline.instant.uptimeNanoseconds
        try validateIdentity()
    }

    /// The persisted request is evidence of exactly one attempt. Revalidate it after decoding
    /// and use a separate deadline check for any new effect.
    public func validateIdentity() throws {
        try provider.validate(operation: operation)
        let scope = try provider.protectedStorageScope()
        guard context.scope == scope, context.operationID == operation.operationID,
              expectedStateRevision.rawValue > 0, expectedStateRevision.rawValue < UInt64.max,
              provider.revision.generation.rawValue < UInt64.max else {
            throw failure(.staleGeneration)
        }
        switch provider.owner {
        case .account:
            guard let settingsScope, let settingsID,
                  settingsScope.kind == .accountProvider, settingsScope.identity == scope,
                  settingsScope.providerID == provider.providerID, settingsID.scope == scope,
                  settingsID.schemaVersion == SettingSchema.v1Version,
                  settingsID.revision == context.configurationRevision,
                  context.generations.account != nil else {
                throw failure(.staleGeneration)
            }
        case .loginAttempt:
            guard headers == .retainWithinOwnerScope, settingsScope == nil, settingsID == nil else {
                throw failure(.invalidInput)
            }
        }
    }

    public func validateEffect(at now: MonotonicInstant, wallTime: Date) throws {
        if Task.isCancelled { throw failure(.cancelled) }
        guard !deadline.isExpired(at: now), !context.isExpired(at: wallTime) else {
            throw failure(.deadlineExceeded)
        }
        try validateIdentity()
    }

    public func failure(_ code: FailureCode, certainty: EffectCertainty = .unavailable) -> Failure {
        let uncertain = certainty == .unknown || certainty == .partial
        return Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .authentication,
            code: code, phase: .committing, retry: uncertain ? .afterReconciliation : .never,
            effectCertainty: code == .cancelled && !uncertain ? .cancelled : certainty,
            recoveryAction: uncertain ? .reconcileEffect : .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: context.scope)
    }

    public var description: String { "ADIResetRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// The runtime closes admission before waiting for borrowers. A returned receipt attests the
/// exact retired generation and the new fence; it contains no reusable ADI or exchange data.
public struct ADIResetRevocation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let request: ADIResetRequest
    public let nextGeneration: ProviderGeneration

    public init(request: ADIResetRequest, nextGeneration: ProviderGeneration) throws {
        try request.validateIdentity()
        guard nextGeneration == (try request.provider.revision.generation.successor()) else {
            throw request.failure(.staleGeneration)
        }
        self.request = request
        self.nextGeneration = nextGeneration
    }

    public var description: String { "ADIResetRevocation(<redacted>)" }
    public var debugDescription: String { description }
}

/// The registered generation owner emits this only after the revoked scope's borrowers drain.
public struct ADIResetDrain: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let revocation: ADIResetRevocation

    @_spi(PrivateStore) public init(revocation: ADIResetRevocation) { self.revocation = revocation }

    public var description: String { "ADIResetDrain(<redacted>)" }
    public var debugDescription: String { description }
}

public protocol ADIResetRuntime: Sendable {
    /// Compare the exact active attempt, state revision, mode and current generations. Close
    /// its admission before acknowledging success or admitting a drain.
    func revokeForReset(_ request: ADIResetRequest) async throws -> ADIResetRevocation
    /// Success attests that no request, callback, borrower or resource from that generation
    /// can race terminal publication. In doubt the runtime retains its admission fence.
    func drainForReset(_ revocation: ADIResetRevocation) async throws -> ADIResetDrain
}

/// The protected owner store records this reservation before M04 can revoke or drain anything.
public struct ADIResetReservation: Hashable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let request: ADIResetRequest
    public let decisionID: DecisionID
    public let stateID: ProviderStateID
    public let referencedIdentifier: SecretRef?
    public let referencedADI: SecretRef?
    public let libraryManifestDigest: SHA256Digest?
    public let protectedGenerations: ContextGenerations

    public init(request: ADIResetRequest, decisionID: DecisionID, state: ProviderStateSnapshot) throws {
        try request.validateIdentity()
        guard state.scope == request.provider, state.revision == request.expectedStateRevision else {
            throw request.failure(.staleGeneration)
        }
        self.request = request
        self.decisionID = decisionID
        stateID = state.stateID
        referencedIdentifier = state.adiIdentifierReference
        referencedADI = state.adiBlobReference
        libraryManifestDigest = state.libraryManifestDigest
        protectedGenerations = state.protectedGenerations
        try validateIdentity()
    }

    public func validateIdentity() throws {
        try request.validateIdentity()
        for reference in [referencedIdentifier, referencedADI].compactMap({ $0 }) {
            try request.provider.validate(reference, generations: protectedGenerations)
        }
        if let referencedIdentifier, referencedADI == referencedIdentifier {
            throw request.failure(.conflictingIdentity)
        }
    }

    public func nextState(drained: ADIResetDrain) throws -> ProviderStateSnapshot {
        try validateIdentity()
        guard drained.revocation.request == request else { throw request.failure(.staleGeneration) }
        let prior = request.provider
        let scope = ProviderScope(installationID: prior.installationID, owner: prior.owner,
            revision: ProviderRevision(providerID: prior.providerID,
                configurationRevision: prior.revision.configurationRevision, generation: drained.revocation.nextGeneration))
        let retain = request.retention == .retainLastGoodADIUntilReplacement
        return try ProviderStateSnapshot(stateID: stateID, scope: scope,
            revision: ProviderStateRevision(rawValue: request.expectedStateRevision.rawValue + 1),
            provisioningStatus: retain ? .quarantined : .unprovisioned,
            adiIdentifierReference: retain ? referencedIdentifier : nil,
            adiBlobReference: retain ? referencedADI : nil,
            libraryManifestDigest: request.retention == .removeAllProviderState ? nil : libraryManifestDigest,
            protectedGenerations: protectedGenerations)
    }

    public var description: String { "ADIResetReservation(<redacted>)" }
    public var debugDescription: String { description }
}

public struct ADIResetReceipt: Hashable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let reservation: ADIResetReservation
    public let stateRevision: ProviderStateRevision
    public let generation: ProviderGeneration
    public let settingsID: ConfigSnapshotID?
    public let storeRevision: UInt64

    public init(reservation: ADIResetReservation, drained: ADIResetDrain,
                settingsID: ConfigSnapshotID?, storeRevision: UInt64) throws {
        try reservation.validateIdentity()
        guard drained.revocation.request == reservation.request else {
            throw reservation.request.failure(.staleGeneration)
        }
        self.reservation = reservation
        stateRevision = ProviderStateRevision(rawValue: reservation.request.expectedStateRevision.rawValue + 1)
        generation = drained.revocation.nextGeneration
        self.settingsID = settingsID
        self.storeRevision = storeRevision
        try validateIdentity()
    }

    public func validateIdentity() throws {
        try reservation.validateIdentity()
        let request = reservation.request
        let settingsMatch: Bool
        if let prior = request.settingsID, let settingsID {
            settingsMatch = settingsID.scope == prior.scope && settingsID.schemaVersion == prior.schemaVersion
                && (request.headers == .remove ? settingsID.revision == (try? prior.revision.successor()) : settingsID == prior)
        } else {
            settingsMatch = settingsID == nil && request.settingsID == nil
        }
        guard storeRevision > 0, settingsMatch,
              stateRevision.rawValue == request.expectedStateRevision.rawValue + 1,
              generation == (try request.provider.revision.generation.successor()) else {
            throw request.failure(.staleGeneration)
        }
    }

    public var description: String { "ADIResetReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

/// Logical release of the reset's exact prior bindings. It cannot certify vault or file deletion.
public struct ADIRetirementReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let reset: ADIResetReceipt
    public let storeRevision: UInt64

    public init(reset: ADIResetReceipt, storeRevision: UInt64) throws {
        try reset.validateIdentity()
        guard storeRevision > reset.storeRevision else { throw reset.reservation.request.failure(.staleGeneration) }
        self.reset = reset
        self.storeRevision = storeRevision
    }

    public var description: String { "ADIRetirementReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ADIResetReadback: Hashable, Sendable {
    case absent
    case reserved(ADIResetReservation)
    case committed(ADIResetReceipt)
}

/// Implementations use the owning M04 repository and M17 writer. Observation cannot
/// redispatch, revoke, delete or reconstruct a missing terminal receipt from presence alone.
public protocol ADIResetStatePort: Sendable {
    func readReset(_ request: ADIResetRequest) async throws -> ADIResetReadback
    func reserveReset(_ request: ADIResetRequest, decisionID: DecisionID) async throws -> ADIResetReservation
    func publishReset(
        _ reservation: ADIResetReservation, drained: ADIResetDrain, settingsID: ConfigSnapshotID?
    ) async throws
    func retireReset(_ receipt: ADIResetReceipt, deadline: MonotonicDeadline) async throws -> ADIRetirementReceipt
}

/// The decision refers to the immutable provider revision and both exact retention choices.
public struct ADIResetConsentPrompt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let request: DecisionRequest
    public let reset: ADIResetRequest

    public init(request: DecisionRequest, reset: ADIResetRequest) throws {
        guard request.operationID == reset.operation.operationID,
              request.attemptID == reset.operation.attemptID,
              request.generations == reset.context.generations, request.deadline == reset.deadline,
              Set(request.choices) == [.approve, .reject] else {
            throw reset.failure(.staleGeneration)
        }
        self.request = request
        self.reset = reset
    }

    public var description: String { "ADIResetConsentPrompt(<redacted>)" }
    public var debugDescription: String { description }
}
