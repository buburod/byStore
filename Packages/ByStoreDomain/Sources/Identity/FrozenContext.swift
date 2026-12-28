import Foundation

public enum GenerationTag {
    public enum Configuration: Sendable {}
    public enum Account: Sendable {}
    public enum Session: Sendable {}
    public enum Team: Sendable {}
    public enum Device: Sendable {}
    public enum Pairing: Sendable {}
    public enum Scope: Sendable {}
    public enum Source: Sendable {}
    public enum Projection: Sendable {}
    public enum NotificationEvent: Sendable {}
    public enum EventSequence: Sendable {}
    public enum ProviderConfiguration: Sendable {}
    public enum Service: Sendable {}
}

public struct Generation<Tag: Sendable>: Hashable, Codable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public func successor() throws -> Self {
        let (nextValue, overflowed) = rawValue.addingReportingOverflow(1)
        guard !overflowed else {
            throw GenerationError.exhausted
        }
        return Self(rawValue: nextValue)
    }
}

public enum GenerationError: Error, Equatable, Sendable {
    case exhausted
}

public typealias ConfigurationRevision = Generation<GenerationTag.Configuration>
public typealias AccountGeneration = Generation<GenerationTag.Account>
public typealias SessionGeneration = Generation<GenerationTag.Session>
public typealias TeamGeneration = Generation<GenerationTag.Team>
public typealias DeviceGeneration = Generation<GenerationTag.Device>
public typealias PairingGeneration = Generation<GenerationTag.Pairing>
public typealias ScopeGeneration = Generation<GenerationTag.Scope>
public typealias SourceGeneration = Generation<GenerationTag.Source>
public typealias ProjectionRevision = Generation<GenerationTag.Projection>
public typealias NotificationGeneration = Generation<GenerationTag.NotificationEvent>
public typealias EventSequence = Generation<GenerationTag.EventSequence>
public typealias ProviderConfigurationRevision = Generation<GenerationTag.ProviderConfiguration>
public typealias ServiceGeneration = Generation<GenerationTag.Service>

public struct ServiceGenerationReference: Hashable, Codable, Sendable {
    public let serviceID: DeviceServiceID
    public let generation: ServiceGeneration

    public init(serviceID: DeviceServiceID, generation: ServiceGeneration) {
        self.serviceID = serviceID
        self.generation = generation
    }
}

public enum InteractionPolicy: String, Hashable, Codable, Sendable {
    /// User decisions require a foreground path; this does not itself authorize an effect.
    case foreground
    /// Read-only work may proceed without a prompt; user decisions are never headless.
    case backgroundReadOnly
}

public struct OperationDeadline: Hashable, Codable, Sendable {
    public let instant: Date

    public init(instant: Date) {
        self.instant = instant
    }

    public func isExpired(at now: Date) -> Bool {
        instant <= now
    }
}

public struct ContextGenerations: Hashable, Codable, Sendable {
    public let account: AccountGeneration?
    public let session: SessionGeneration?
    public let team: TeamGeneration?
    public let device: DeviceGeneration?
    public let pairing: PairingGeneration?

    public init(
        account: AccountGeneration? = nil,
        session: SessionGeneration? = nil,
        team: TeamGeneration? = nil,
        device: DeviceGeneration? = nil,
        pairing: PairingGeneration? = nil
    ) {
        self.account = account
        self.session = session
        self.team = team
        self.device = device
        self.pairing = pairing
    }
}

public struct OperationPlanDigests: Hashable, Codable, Sendable {
    public let artifact: ArtifactPlanDigest?
    public let profile: ProfilePlanDigest?
    public let identity: IdentityPlanDigest?

    public init(
        artifact: ArtifactPlanDigest? = nil,
        profile: ProfilePlanDigest? = nil,
        identity: IdentityPlanDigest? = nil
    ) {
        self.artifact = artifact
        self.profile = profile
        self.identity = identity
    }
}

public enum FrozenContextError: Error, Equatable, Sendable {
    case accountGenerationRequiresAccount
    case sessionGenerationRequiresAccount
    case teamGenerationRequiresAccountAndTeam
    case deviceGenerationRequiresDevice
    case pairingGenerationRequiresDevice
    case backgroundTriggerRequiresDeviceGeneration
}

/// Immutable operation references and plan digests; credentials and raw payloads have no fields here.
public struct FrozenContext: Hashable, Codable, Sendable {
    // Keep scope correlation out of the inline journal value so nested owner records remain
    // safe to copy on a persistence queue. The binding compares by value.
    private final class ScopeBinding: Hashable, Sendable {
        let scope: Scope
        let triggerID: TriggerID?

        init(scope: Scope, triggerID: TriggerID?) {
            self.scope = scope
            self.triggerID = triggerID
        }

        static func == (lhs: ScopeBinding, rhs: ScopeBinding) -> Bool {
            lhs.scope == rhs.scope && lhs.triggerID == rhs.triggerID
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(scope)
            hasher.combine(triggerID)
        }
    }

    private let binding: ScopeBinding

    public let operationID: OperationID
    public var scope: Scope { binding.scope }
    public let configurationRevision: ConfigurationRevision
    public let generations: ContextGenerations
    public let deadline: OperationDeadline
    public let interactionPolicy: InteractionPolicy
    public let planDigests: OperationPlanDigests
    /// A durable P18 correlation for an M11 child. No OS assertion or completion token is persisted.
    public var backgroundTriggerID: TriggerID? { binding.triggerID }

    public init(
        operationID: OperationID,
        scope: Scope,
        configurationRevision: ConfigurationRevision,
        generations: ContextGenerations,
        deadline: OperationDeadline,
        interactionPolicy: InteractionPolicy,
        planDigests: OperationPlanDigests = OperationPlanDigests(),
        backgroundTriggerID: TriggerID? = nil
    ) throws {
        if generations.account != nil && scope.accountID == nil {
            throw FrozenContextError.accountGenerationRequiresAccount
        }
        if generations.session != nil && scope.accountID == nil {
            throw FrozenContextError.sessionGenerationRequiresAccount
        }
        if generations.team != nil && (scope.accountID == nil || scope.teamID == nil) {
            throw FrozenContextError.teamGenerationRequiresAccountAndTeam
        }
        if generations.device != nil && scope.deviceID == nil {
            throw FrozenContextError.deviceGenerationRequiresDevice
        }
        if generations.pairing != nil && scope.deviceID == nil {
            throw FrozenContextError.pairingGenerationRequiresDevice
        }

        if backgroundTriggerID != nil && (scope.deviceID == nil || generations.device == nil) {
            throw FrozenContextError.backgroundTriggerRequiresDeviceGeneration
        }

        self.operationID = operationID
        binding = ScopeBinding(scope: scope, triggerID: backgroundTriggerID)
        self.configurationRevision = configurationRevision
        self.generations = generations
        self.deadline = deadline
        self.interactionPolicy = interactionPolicy
        self.planDigests = planDigests
    }

    public func hasCurrentGenerations(_ current: ContextGenerations) -> Bool {
        generations == current
    }

    public func isExpired(at now: Date) -> Bool {
        deadline.isExpired(at: now)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let operationID = try container.decode(OperationID.self, forKey: .operationID)
        let scope = try container.decode(Scope.self, forKey: .scope)
        let configurationRevision = try container.decode(ConfigurationRevision.self, forKey: .configurationRevision)
        let generations = try container.decode(ContextGenerations.self, forKey: .generations)
        let deadline = try container.decode(OperationDeadline.self, forKey: .deadline)
        let interactionPolicy = try container.decode(InteractionPolicy.self, forKey: .interactionPolicy)
        let planDigests = try container.decode(OperationPlanDigests.self, forKey: .planDigests)
        let backgroundTriggerID = try container.decodeIfPresent(TriggerID.self, forKey: .backgroundTriggerID)

        do {
            try self.init(
                operationID: operationID,
                scope: scope,
                configurationRevision: configurationRevision,
                generations: generations,
                deadline: deadline,
                interactionPolicy: interactionPolicy,
                planDigests: planDigests,
                backgroundTriggerID: backgroundTriggerID
            )
        } catch {
            throw DecodingError.dataCorruptedError(
                forKey: .generations,
                in: container,
                debugDescription: "The frozen context contains a generation outside its scope."
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(operationID, forKey: .operationID)
        try container.encode(scope, forKey: .scope)
        try container.encode(configurationRevision, forKey: .configurationRevision)
        try container.encode(generations, forKey: .generations)
        try container.encode(deadline, forKey: .deadline)
        try container.encode(interactionPolicy, forKey: .interactionPolicy)
        try container.encode(planDigests, forKey: .planDigests)
        try container.encodeIfPresent(backgroundTriggerID, forKey: .backgroundTriggerID)
    }

    private enum CodingKeys: String, CodingKey {
        case operationID
        case scope
        case configurationRevision
        case generations
        case deadline
        case interactionPolicy
        case planDigests
        case backgroundTriggerID
    }
}

