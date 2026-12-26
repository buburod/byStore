import ByStoreDomain
import Foundation

/// Scoped M10 admission and observation for remote-server mode. Configuration effects stay
/// with M02. Mutations and their operation journal stay with their existing owners.
public struct RemoteServerMode: Sendable {
    public enum Preference: Hashable, Sendable {
        case localVPN
        case remoteServer
    }

    public enum Review: Sendable, CustomDebugStringConvertible {
        case localVPN(ConfigSnapshotID)
        case awaitingActivation(saved: ConfigSnapshotID, active: ConfigSnapshotID)
        case remote(Binding)

        public var debugDescription: String { "RemoteServerMode.Review(<redacted>)" }
    }

    public struct Binding: Sendable, CustomDebugStringConvertible {
        public let report: DeviceReadinessReport

        fileprivate init(report: DeviceReadinessReport) { self.report = report }

        public var debugDescription: String { "RemoteServerMode.Binding(<redacted>)" }
    }

    public struct Submission: Sendable, CustomDebugStringConvertible {
        public let route: Binding
        public let command: DeviceCommand
        public let lease: DeviceLease
        public let effect: EffectIntent

        fileprivate init(route: Binding, command: DeviceCommand, lease: DeviceLease, effect: EffectIntent) {
            self.route = route
            self.command = command
            self.lease = lease
            self.effect = effect
        }

        public var debugDescription: String { "RemoteServerMode.Submission(<redacted>)" }
    }

    public enum SubmittedOutcome: Sendable, CustomDebugStringConvertible {
        case readBack(Submission, DeviceObservation)
        case recoveryRequired(Submission, OperationRecoveryReason, Failure)

        public var debugDescription: String { "RemoteServerMode.SubmittedOutcome(<redacted>)" }
    }

    public typealias Select = @Sendable (ReadinessRequest) async throws -> DeviceReadinessSelection
    public typealias ReadBack = @Sendable (Submission) async throws -> DeviceObservation

    private let configuration: any ConfigurationPort
    private let readiness: DeviceReadiness
    private let clock: any MonotonicClock
    private let select: Select

    public init(configuration: any ConfigurationPort, readiness: DeviceReadiness, clock: any MonotonicClock,
                select: @escaping Select) {
        self.configuration = configuration
        self.readiness = readiness
        self.clock = clock
        self.select = select
    }

    /// The mode switch changes SET-094 only. M02 handles explicit authorization, persistence,
    /// drain and activation. The existing address editor owns SET-096.
    public func preview(_ preference: Preference, expected: ConfigSnapshotID, context: FrozenContext) async throws -> ChangePlan {
        let scope = try SettingScope(identity: context.scope)
        guard scope.kind == .device else {
            throw Failure(classification: .init(domain: .configuration, code: .invalidInput, phase: .validating,
                          retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
                          operationID: context.operationID, scope: context.scope)
        }
        let identity = SettingIdentity(id: try SettingID(M10Settings.useLocalVPNSettingID), scope: scope)
        let draft = try ConfigDraft(scope: scope, baseSnapshotID: expected, context: context,
                                    changes: [.set(SettingValue(boolean: preference == .localVPN), for: identity)])
        return try await configuration.preview(draft, expectedRevision: expected.revision.rawValue)
    }

    public func review(_ request: ReadinessRequest, expected: ConfigSnapshotID) async throws -> Review {
        let current = try await state(request, expected: expected)
        if current.selection.configuration != expected {
            return .awaitingActivation(saved: expected, active: current.selection.configuration)
        }
        if current.settings.prefersLocalVPNPath { return .localVPN(expected) }

        try validateRemote(current.selection, settings: current.settings)
        let report = try await readiness.inspect(request)
        guard report.selection == current.selection else { throw failure(.staleGeneration, request.context) }
        let binding = Binding(report: report)
        try await checkCurrent(binding)
        try await readiness.validate(report)
        return .remote(binding)
    }

    /// Freeze the exact P12 route before the operation owner records submission and performs
    /// the authorized command. This step makes no journal entry and issues no device command.
    public func bind(_ command: DeviceCommand, lease: DeviceLease, effect: EffectIntent, route: Binding) async throws -> Submission {
        let report = route.report
        let context = report.request.context
        try await checkCurrent(route)
        try await readiness.validate(report)
        guard report.request.requiredFacts.isSuperset(of: [.requiredService, .operationPrerequisites]),
              report.satisfiesRequest(at: clock.now()),
              let service = report.selection.service, service.capability == command.requiredCapability,
              service.key.service == lease.serviceGeneration.serviceID else {
            throw failure(.unavailable, context)
        }
        let submission = Submission(route: route, command: command, lease: lease, effect: effect)
        try validateLease(submission)
        return submission
    }

    /// Read the original owner's independently submitted effect. A changed route cannot
    /// reopen the command, issue a replacement lease or borrow the new endpoint for readback.
    /// The owner uses the original intent and reason with its existing recovery journal.
    public func observeSubmitted(_ original: Submission, journaled: OperationEffect,
                                 readBack: ReadBack) async throws -> SubmittedOutcome {
        let context = original.route.report.request.context
        guard journaled.intent == original.effect, journaled.isUnresolved else {
            throw failure(.staleGeneration, context)
        }
        do {
            try await checkCurrent(original.route)
            try validateLease(original)
            let result = try await readBack(original)
            try await checkCurrent(original.route)
            try validateLease(original)
            if case .unavailable(let primary) = result.result {
                guard result.observedSubjects.isEmpty || result.observedSubjects == original.effect.subjectIDs else {
                    throw failure(.staleGeneration, context)
                }
                return recovery(original, bound(primary, context, fallback: .unknownOutcome))
            }
            try result.validate(for: original.effect, currentScope: context.scope, currentGenerations: context.generations)
            guard case .effect(let receipt) = result.result,
                  receipt.serviceGeneration == original.lease.serviceGeneration else { throw failure(.staleGeneration, context) }
            guard result.evidence == .readBackVerified, receipt.certainty == .confirmed else {
                return recovery(original, failure(receipt.certainty == .partial ? .partialEffect : .unknownOutcome,
                                                  context, certainty: receipt.certainty))
            }
            guard receipt.evidence.level == .independentlyObserved || receipt.evidence.level == .cryptographicallyVerified,
                  original.effect.desiredDigest.map({
                      receipt.evidence.expectedDigest == $0 && receipt.evidence.actualDigest == $0
                  }) ?? true,
                  receipt.evidence.expectedDigest.map({ receipt.evidence.actualDigest == $0 }) ?? true else {
                throw failure(.integrityFailure, context)
            }
            return .readBack(original, result)
        } catch {
            return recovery(original, bound(error, context, fallback: .unknownOutcome))
        }
    }

    private func checkCurrent(_ route: Binding) async throws {
        let report = route.report
        let initial = report.selection
        let current = try await state(report.request, expected: initial.configuration)
        guard current.selection == initial else { throw failure(.staleGeneration, report.request.context) }
        try validateRemote(current.selection, settings: current.settings)
    }

    private func state(_ request: ReadinessRequest, expected: ConfigSnapshotID) async throws
        -> (selection: DeviceReadinessSelection, settings: M10DeviceConnectivityConfiguration) {
        let context = request.context
        try checkContext(request)
        let deviceScope = try Scope(installationID: context.scope.installationID, deviceID: request.expectedDevice)
        let settingScope = try SettingScope(identity: deviceScope)
        guard expected.scope == deviceScope else { throw failure(.staleGeneration, context) }
        let selection: DeviceReadinessSelection
        do {
            selection = try await select(request)
        } catch {
            try checkContext(request)
            throw bound(error, context, fallback: .unavailable)
        }
        try context.validate(currentScope: selection.context.scope, currentGenerations: selection.context.generations,
                             at: clock.now(), expectedDevice: request.expectedDevice)
        guard selection.context == context, selection.configuration.scope == deviceScope,
              selection.generation.rawValue > 0 else { throw failure(.staleGeneration, context) }
        do {
            let snapshot = try await configuration.snapshot(settingScope)
            try checkContext(request)
            guard snapshot.id == expected else { throw failure(.staleGeneration, context) }
            let settings = try M10DeviceConnectivityConfiguration(snapshot: snapshot, expectedScope: settingScope,
                                                                   expectedRevision: expected.revision)
            return (selection, settings)
        } catch {
            try checkContext(request)
            throw bound(error, context, ownerScope: deviceScope, fallback: .persistenceFailure)
        }
    }

    private func validateRemote(_ selection: DeviceReadinessSelection, settings: M10DeviceConnectivityConfiguration) throws {
        let context = selection.context
        guard !settings.prefersLocalVPNPath, selection.route == .remote, let endpoint = selection.endpoint,
              selection.backend.identifier == settings.gatewayBackendPreference.rawValue else {
            throw failure(.staleGeneration, context)
        }
        guard let address = try? M10IPAddress(endpoint.host), address == settings.effectiveRemoteServerAddress,
              selection.protocolKind != .remotePairing || (settings.remotePairingPortOverride.map({ endpoint.port == $0 }) ?? true) else {
            throw failure(.integrityFailure, context)
        }
    }

    private func validateLease(_ original: Submission) throws {
        let context = original.route.report.request.context
        guard original.lease.operation == context.operation else { throw failure(.staleGeneration, context) }
        do {
            try original.command.validate(lease: original.lease, effect: original.effect, currentScope: context.scope,
                                          currentGenerations: context.generations, at: clock.now())
        } catch {
            throw bound(error, context, fallback: .integrityFailure)
        }
    }

    private func checkContext(_ request: ReadinessRequest) throws {
        let context = request.context
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now(),
                             expectedDevice: request.expectedDevice)
    }

    private func failure(_ code: FailureCode, _ context: DeviceRequestContext, certainty: EffectCertainty = .unavailable) -> Failure {
        let terminal = code == .cancelled || code == .deadlineExceeded
        return bind(.init(domain: terminal ? .cancellation : .device, code: code, phase: .observing,
                          retry: .never, effectCertainty: code == .cancelled ? .cancelled : certainty, recoveryAction: .none), context)
    }

    private func bound(_ error: any Error, _ context: DeviceRequestContext, ownerScope: Scope? = nil,
                       fallback: FailureCode) -> Failure {
        guard let primary = error as? Failure else { return failure(error is CancellationError ? .cancelled : fallback, context) }
        guard primary.scope.map({ $0 == context.scope || $0 == ownerScope }) ?? true,
              primary.operationID.map({ $0 == context.operation.operationID }) ?? true,
              primary.attemptID.map({ $0 == context.operation.attemptID }) ?? true else { return failure(.staleGeneration, context) }
        return bind(primary.classification, context)
    }

    private func recovery(_ original: Submission, _ primary: Failure) -> SubmittedOutcome {
        let partial = primary.effectCertainty == .partial
        let failure = bind(.init(domain: primary.domain, code: primary.code, phase: .observing,
            retry: .afterReconciliation, effectCertainty: partial ? .partial : .unknown, recoveryAction: .reconcileEffect),
            original.route.report.request.context)
        return .recoveryRequired(original, partial ? .partialEffect : .effectOutcomeUnknown, failure)
    }

    private func bind(_ classification: FailureClassification, _ context: DeviceRequestContext) -> Failure {
        Failure(classification: classification, operationID: context.operation.operationID, attemptID: context.operation.attemptID,
                scope: context.scope)
    }
}
