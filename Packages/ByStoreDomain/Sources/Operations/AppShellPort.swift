import Foundation

/// The reason the application scene is being constructed or restored.
public enum LaunchReason: String, CaseIterable, Hashable, Sendable {
    case processStart
    case sceneConnection
    case externalAction
}

/// Opaque, non-secret reference to an action staged by the application boundary.
/// The referenced action's untrusted payload is resolved and validated by its owner.
public struct PendingActionReference: Hashable, Sendable {
    public let id: UUID

    public init(id: UUID) {
        self.id = id
    }
}

public struct LaunchInput: Hashable, Sendable {
    public let sceneReason: LaunchReason
    public let pendingAction: PendingActionReference?

    public init(sceneReason: LaunchReason, pendingAction: PendingActionReference? = nil) {
        self.sceneReason = sceneReason
        self.pendingAction = pendingAction
    }
}

public enum LaunchReadiness: String, CaseIterable, Hashable, Sendable {
    case ready
    case notReady
}

public enum OnboardingStep: String, CaseIterable, Hashable, Sendable {
    case welcome
    case pairing
    case externalVPN
    case account
    case completion
}

/// Redacted recovery observation for this launch. It carries no authority to retry effects.
public enum LaunchRecoveryState: Hashable, Sendable {
    case notObserved
    case complete
    case requiresReview
    case observationBlocked
}

/// Snapshot of startup readiness and non-secret restoration work.
public struct LaunchSnapshot: Hashable, Sendable {
    public let schemaReadiness: LaunchReadiness
    public let configurationReadiness: LaunchReadiness
    public let recovery: LaunchRecoveryState
    public let interruptedOperationIDs: [OperationID]
    public let onboardingSteps: [OnboardingStep]

    public init(
        schemaReadiness: LaunchReadiness,
        configurationReadiness: LaunchReadiness,
        interruptedOperationIDs: [OperationID],
        onboardingSteps: [OnboardingStep],
        recovery: LaunchRecoveryState = .notObserved
    ) {
        self.schemaReadiness = schemaReadiness
        self.configurationReadiness = configurationReadiness
        self.recovery = recovery
        self.interruptedOperationIDs = interruptedOperationIDs
        self.onboardingSteps = onboardingSteps
    }
}

/// Registered route classes. Raw URLs and arbitrary query values stay at the app ingress boundary.
public enum RegisteredRouteHost: String, CaseIterable, Hashable, Sendable {
    case install
    case source
    case pairing
    case certificate
    case backupResponse
    case action
}

/// Correlation value for one expected callback. The route owner enforces single use.
public struct RouteNonce: Hashable, Sendable {
    public let id: UUID

    public init(id: UUID) {
        self.id = id
    }
}

/// A bounded route reference after ingress parsing; it carries no raw URL or secret query data.
public struct UntrustedRoute: Hashable, Sendable {
    public let host: RegisteredRouteHost
    public let actionReference: PendingActionReference
    public let nonce: RouteNonce

    public init(
        host: RegisteredRouteHost,
        actionReference: PendingActionReference,
        nonce: RouteNonce
    ) {
        self.host = host
        self.actionReference = actionReference
        self.nonce = nonce
    }
}

/// A route can preview an action, request confirmation, or navigate to an existing operation.
public enum RouteDecision: Hashable, Sendable {
    case preview(PendingActionReference)
    case confirmation(PendingActionReference)
    case operationNavigation(OperationID)
}

public enum AppScenePhase: String, CaseIterable, Hashable, Sendable {
    case active
    case inactive
    case background
}

/// Domain-facing application shell boundary. SwiftUI and platform lifecycle values are mapped by the app.
public protocol AppShellPort: Sendable {
    func bootstrap(_ launch: LaunchInput) async throws -> LaunchSnapshot
    func route(_ input: UntrustedRoute, interaction: InteractionPolicy) async throws -> RouteDecision
    func answer(_ request: DecisionID, with answer: DecisionAnswer) async throws
    func transition(_ phase: AppScenePhase) async
}
