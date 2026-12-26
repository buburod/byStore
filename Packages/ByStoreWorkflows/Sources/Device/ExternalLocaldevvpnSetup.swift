import ByStoreDomain
import Foundation

/// One M10 setup attempt for the current external device route. All platform observations and
/// external dispatch are injected. The owner constructs a new attempt for a new explicit action.
public actor ExternalLocaldevvpnSetup {
    public enum Path: Hashable, Sendable {
        case localDevVPN
        case wireGuard
    }

    public enum Companion: Hashable, Sendable {
        case installed
        case unavailable
        case unobserved
    }

    public enum Network: Hashable, Sendable {
        case wiFi
        case cellular
        case otherOrUnobserved
    }

    public enum CompetingTunnel: Hashable, Sendable {
        case noneObserved
        case detected
        case unobserved
    }

    public struct OwnerObservation: Hashable, Sendable, CustomDebugStringConvertible {
        public let route: LocalRouteOwnerView
        public let localDevVPN: Companion
        public let network: Network
        public let competingTunnel: CompetingTunnel

        public init(route: LocalRouteOwnerView, localDevVPN: Companion, network: Network, competingTunnel: CompetingTunnel) {
            self.route = route
            self.localDevVPN = localDevVPN
            self.network = network
            self.competingTunnel = competingTunnel
        }

        public var debugDescription: String { "ExternalLocaldevvpnSetup.OwnerObservation(<redacted>)" }
    }

    public struct Review: Sendable, CustomDebugStringConvertible {
        public enum Status: Hashable, Sendable {
            case remoteRoute
            case awaitingActivation
            case competingTunnel
            case tunnelUnobserved
            case companionUnobserved
            case canOpenLocalDevVPN
            case offerWireGuard
            case wireGuardRequiresWiFi
            case wireGuardCellularUnsupported
            case wireGuardRequiresOptIn
            case wireGuardManualSetup
            case readinessObserved
        }

        public let observation: OwnerObservation
        public let status: Status
        public let readiness: DeviceReadinessReport?

        public var debugDescription: String { "ExternalLocaldevvpnSetup.Review(\(status), <redacted>)" }
    }

    public enum ReturnSignal: Sendable, CustomDebugStringConvertible {
        case foreground
        case callback(URL)

        public var debugDescription: String { "ExternalLocaldevvpnSetup.ReturnSignal(<redacted>)" }
    }

    public enum LaunchResult: Hashable, Sendable {
        case rejected
        case launchAccepted
    }

    public typealias ObserveOwner = @Sendable (DeviceRequestContext) async throws -> OwnerObservation
    /// The app's foreground opener revalidates the frozen owner observation and cancellation
    /// before dispatch. A true return confirms only URL handoff. A failure after dispatch
    /// requires fresh independent observation.
    public typealias OpenCompanion = @Sendable (URL, OwnerObservation) async throws -> Bool

    private enum LaunchPhase {
        case idle, admitting, opening, awaitingReturn, observingReturn, finished
    }

    private let request: ReadinessRequest
    private let expectedConfiguration: ConfigSnapshotID
    private let configuration: any ConfigurationPort
    private let readiness: DeviceReadiness
    private let decisions: any DecisionPort
    private let clock: any MonotonicClock
    private let observeOwner: ObserveOwner
    private let openCompanion: OpenCompanion
    private var launchPhase = LaunchPhase.idle

    public init(request: ReadinessRequest, expectedConfiguration: ConfigSnapshotID, configuration: any ConfigurationPort,
                readiness: DeviceReadiness, decisions: any DecisionPort, clock: any MonotonicClock,
                observeOwner: @escaping ObserveOwner, openCompanion: @escaping OpenCompanion) {
        self.request = request
        self.expectedConfiguration = expectedConfiguration
        self.configuration = configuration
        self.readiness = readiness
        self.decisions = decisions
        self.clock = clock
        self.observeOwner = observeOwner
        self.openCompanion = openCompanion
    }

    /// Each review re-reads the owner and selected active M02 revision. Only a selected tunnel
    /// can proceed through DeviceReadiness's independent TCP, peer and service observations.
    public func review(_ path: Path) async throws -> Review {
        let (settings, observation) = try await current()
        let status = setupStatus(path, settings: settings, observation: observation)
        guard status == .readinessObserved, let tunnel = observation.route.tunnel else {
            return Review(observation: observation, status: status, readiness: nil)
        }
        let report = try await readiness.inspect(request)
        let selection = report.selection
        guard selection.context == request.context, selection.configuration == expectedConfiguration,
              selection.route == .localNetwork, selection.generation == observation.route.routeGeneration,
              selection.endpoint?.interface == tunnel.interface.value else {
            throw failure(.staleGeneration)
        }
        guard try await current().1 == observation else { throw failure(.staleGeneration) }
        try await readiness.validate(report)
        return Review(observation: observation, status: status, readiness: report)
    }

    /// Only this foreground, expressly consented action may send the fixed supported enable URI.
    public func openLocalDevVPN(interaction: InteractionPolicy) async throws -> LaunchResult {
        guard interaction == .foreground else { throw failure(.userRejected) }
        guard case .idle = launchPhase else { throw failure(.staleGeneration) }
        launchPhase = .admitting
        defer { if case .admitting = launchPhase { launchPhase = .finished } }
        let first = try await current()
        guard setupStatus(.localDevVPN, settings: first.0, observation: first.1) == .canOpenLocalDevVPN else {
            throw failure(.unavailable)
        }

        let context = request.context
        let question = try DecisionRequest(id: .init(rawValue: UUID()), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, generations: context.generations, deadline: context.deadline,
            choices: [.approve, .reject])
        let answer: DecisionAnswer
        do {
            answer = try await decisions.request(question, interaction: interaction)
        } catch {
            try checkContext()
            throw bound(error, fallback: .unavailable)
        }
        let latest = try await current()
        guard latest.1 == first.1 else { throw failure(.staleGeneration) }
        let validation = DecisionValidationContext(operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, generations: context.generations)
        let choice: DecisionChoice
        do {
            choice = try question.validate(answer, in: validation, at: clock.now())
        } catch let error as DecisionValidationError {
            if error == .expired { throw failure(.deadlineExceeded) }
            throw failure(error == .choiceNotOffered ? .userRejected : .staleGeneration)
        }
        guard choice == .approve else { throw failure(.userRejected) }
        guard let url = URL(string: "localdevvpn://enable?scheme=bystore") else { throw failure(.invariantViolation) }
        try checkContext()

        launchPhase = .opening
        let accepted: Bool
        do {
            accepted = try await openCompanion(url, latest.1)
        } catch {
            launchPhase = .awaitingReturn
            throw unresolved(bound(error, fallback: .unknownOutcome))
        }
        guard accepted else {
            launchPhase = .finished
            try checkContext()
            return .rejected
        }
        launchPhase = .awaitingReturn
        do {
            _ = try await current()
        } catch {
            throw unresolved(bound(error, fallback: .unknownOutcome))
        }
        return .launchAccepted
    }

    /// The companion's return scheme carries no identity or success data. It can only request
    /// the same independent recheck as foregrounding by hand after the admitted launch.
    public func observeReturn(_ signal: ReturnSignal, scene: AppScenePhase) async throws -> Review {
        if case .callback(let url) = signal, url.absoluteString != "bystore://" {
            throw failure(.invalidInput)
        }
        guard scene == .active else { throw failure(.unavailable) }
        guard case .awaitingReturn = launchPhase else { throw failure(.staleGeneration) }
        launchPhase = .observingReturn
        do {
            let result = try await review(.localDevVPN)
            launchPhase = .finished
            return result
        } catch {
            launchPhase = .awaitingReturn
            throw error
        }
    }

    private func setupStatus(_ path: Path, settings: M10DeviceConnectivityConfiguration,
                             observation: OwnerObservation) -> Review.Status {
        guard observation.route.activeConfiguration == expectedConfiguration else { return .awaitingActivation }
        guard settings.prefersLocalVPNPath else { return .remoteRoute }
        if observation.competingTunnel == .detected { return .competingTunnel }

        switch path {
        case .localDevVPN:
            if let tunnel = observation.route.tunnel {
                return tunnel.provider == .localDevVPN ? .readinessObserved : .competingTunnel
            }
            switch observation.localDevVPN {
            case .unavailable: return .offerWireGuard
            case .unobserved: return .companionUnobserved
            case .installed:
                return observation.competingTunnel == .noneObserved ? .canOpenLocalDevVPN : .tunnelUnobserved
            }
        case .wireGuard:
            if observation.network == .cellular { return .wireGuardCellularUnsupported }
            guard observation.network == .wiFi else { return .wireGuardRequiresWiFi }
            guard settings.isEMPForWireGuardEnabled else { return .wireGuardRequiresOptIn }
            if let tunnel = observation.route.tunnel {
                return tunnel.provider == .wireGuardWiFi ? .readinessObserved : .competingTunnel
            }
            return observation.competingTunnel == .noneObserved ? .wireGuardManualSetup : .tunnelUnobserved
        }
    }

    private func current() async throws -> (M10DeviceConnectivityConfiguration, OwnerObservation) {
        try checkContext()
        let context = request.context
        let scope = try Scope(installationID: context.scope.installationID, deviceID: request.expectedDevice)
        let settingScope = try SettingScope(identity: scope)
        guard expectedConfiguration.scope == scope else { throw failure(.staleGeneration) }
        let observation: OwnerObservation
        do {
            observation = try await observeOwner(context)
        } catch {
            try checkContext()
            throw bound(error, fallback: .unavailable)
        }
        let current = observation.route.context
        try context.validate(currentScope: current.scope, currentGenerations: current.generations, at: clock.now(),
                             expectedDevice: request.expectedDevice)
        guard current == context, observation.route.routeGeneration.rawValue > 0,
              observation.route.activeConfiguration.map({ $0.scope == scope }) ?? true else {
            throw failure(.staleGeneration)
        }
        do {
            let snapshot = try await configuration.snapshot(settingScope)
            try checkContext()
            guard snapshot.id == expectedConfiguration else { throw failure(.staleGeneration) }
            let settings = try M10DeviceConnectivityConfiguration(snapshot: snapshot, expectedScope: settingScope,
                                                                   expectedRevision: expectedConfiguration.revision)
            return (settings, observation)
        } catch {
            try checkContext()
            throw bound(error, ownerScope: scope, fallback: .persistenceFailure)
        }
    }

    private func checkContext() throws {
        let context = request.context
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now(),
                             expectedDevice: request.expectedDevice)
    }

    private func failure(_ code: FailureCode) -> Failure {
        let terminal = code == .cancelled || code == .deadlineExceeded
        return bind(.init(domain: terminal ? .cancellation : .device, code: code, phase: .observing,
                          retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
                          recoveryAction: .none))
    }

    private func bound(_ error: any Error, ownerScope: Scope? = nil, fallback: FailureCode) -> Failure {
        guard let primary = error as? Failure else { return failure(error is CancellationError ? .cancelled : fallback) }
        let context = request.context
        guard primary.scope.map({ $0 == context.scope || $0 == ownerScope }) ?? true,
              primary.operationID.map({ $0 == context.operation.operationID }) ?? true,
              primary.attemptID.map({ $0 == context.operation.attemptID }) ?? true else { return failure(.staleGeneration) }
        return bind(primary.classification)
    }

    private func unresolved(_ failure: Failure) -> Failure {
        bind(.init(domain: failure.domain, code: failure.code, phase: .submitted, retry: .afterReconciliation,
                   effectCertainty: failure.effectCertainty == .partial ? .partial : .unknown, recoveryAction: .reconcileEffect))
    }

    private func bind(_ classification: FailureClassification) -> Failure {
        let context = request.context
        return Failure(classification: classification, operationID: context.operation.operationID,
                       attemptID: context.operation.attemptID, scope: context.scope)
    }
}
