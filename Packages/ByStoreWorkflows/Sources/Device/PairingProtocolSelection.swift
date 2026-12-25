import ByStoreDomain
import Foundation

/// A boot proposal or repair prompt. Even a recorded protocol requires current peer and route verification.
public struct PairingProtocolReview: Sendable, CustomDebugStringConvertible {
    public enum Recommendation: Equatable, Sendable {
        case verify(PairingProtocol)
        case choose(preferred: PairingProtocol?, available: Set<PairingProtocol>)
        case needsPairing
    }

    public let savedSnapshotID: ConfigSnapshotID
    public let preferred: M10PairingProtocolValue?
    public let owner: PairingProtocolOwnerView
    public let recommendation: Recommendation

    public var debugDescription: String { "PairingProtocolReview(<redacted>)" }
}

/// Uses M02's existing save-and-drain plan for a preference, and M10's admitted scoped
/// selection for a separately confirmed active choice. Neither operation grants readiness.
public actor PairingProtocolSelection {
    private let configuration: ConfigurationService
    private let monotonic: any MonotonicClock
    private let wall: any ConfigurationWorkflowClock
    private let devices: any PairingProtocolOwnerPort
    private let preferenceID: SettingID
    private var selecting = false
    private var savingPreference = false

    public init(configuration: ConfigurationService, monotonic: any MonotonicClock,
                wall: any ConfigurationWorkflowClock = SystemConfigurationWorkflowClock(),
                devices: any PairingProtocolOwnerPort) throws {
        self.configuration = configuration
        self.monotonic = monotonic
        self.wall = wall
        self.devices = devices
        preferenceID = try SettingID(M10Settings.preferredPairingProtocolSettingID)
    }

    public func review(_ context: DeviceRequestContext, expected: ConfigSnapshotID) async throws -> PairingProtocolReview {
        let scope = try settingScope(for: context)
        guard scope.identity == expected.scope else { throw PairingProtocolFailure.make(.staleGeneration, context) }
        let snapshot = try await configuration.snapshot(scope)
        try check(context)
        let settings = try M10DeviceConnectivityConfiguration(snapshot: snapshot, expectedScope: scope,
                                                               expectedRevision: expected.revision)
        guard snapshot.id == expected else { throw PairingProtocolFailure.make(.staleGeneration, context) }
        let owner = try await checkedOwner(context)
        guard owner.generations == context.generations else { throw PairingProtocolFailure.make(.staleGeneration, context) }
        // Verify both observations across suspension; a pending switch can advance the
        // owner revision even when the saved preference has not changed.
        let current = try await configuration.snapshot(scope)
        try check(context)
        guard current.id == snapshot.id, try await checkedOwner(context) == owner else {
            throw PairingProtocolFailure.make(.staleGeneration, context)
        }
        let preferred = settings.preferredPairingProtocol
        let available = owner.available
        let recommendation: PairingProtocolReview.Recommendation
        if available.isEmpty {
            recommendation = .needsPairing
        } else if let protocolKind = preferred?.deviceProtocol {
            recommendation = available.contains(protocolKind)
                ? .verify(protocolKind) : .choose(preferred: protocolKind, available: available)
        } else if let recorded = owner.selected?.peer.protocolKind, available.contains(recorded) {
            recommendation = .verify(recorded)
        } else {
            recommendation = .choose(preferred: nil, available: available)
        }
        return PairingProtocolReview(savedSnapshotID: snapshot.id, preferred: preferred, owner: owner,
                                     recommendation: recommendation)
    }

    public func previewPreference(_ preferred: PairingProtocol?, expected: ConfigSnapshotID,
                                  context: FrozenContext) async throws -> ChangePlan {
        let scope = try SettingScope(identity: expected.scope)
        guard scope.kind == .device, context.scope == expected.scope,
              context.configurationRevision == expected.revision,
              context.generations.device != nil, context.generations.pairing != nil,
              context.interactionPolicy == .foreground else {
            throw PairingProtocolFailure.make(.invalidInput, scope: context.scope)
        }
        let identity = SettingIdentity(id: preferenceID, scope: scope)
        let change: SettingChange
        switch preferred {
        case .lockdown: change = .set(try SettingValue(string: M10PairingProtocolValue.lockdown.rawValue), for: identity)
        case .remotePairing: change = .set(try SettingValue(string: M10PairingProtocolValue.remotePairing.rawValue), for: identity)
        case nil: change = .reset(identity)
        }
        let draft = try ConfigDraft(scope: scope, baseSnapshotID: expected, context: context, changes: [change])
        let plan = try await configuration.preview(draft, expectedRevision: expected.revision.rawValue)
        guard plan.baseSnapshotID == expected, plan.validation.context == context, plan.validation.changes == [change] else {
            throw PairingProtocolFailure.make(.staleGeneration, scope: context.scope)
        }
        return plan
    }

    public func savePreference(_ plan: ChangePlan) async throws -> ConfigurationPlanApplyResult {
        let context = plan.validation.context
        guard plan.scope.kind == .device, context.interactionPolicy == .foreground,
              plan.scope.identity == context.scope, context.generations.device != nil, context.generations.pairing != nil,
              plan.importCandidate == nil, plan.validation.providerRegistryCandidate == nil,
              plan.validation.applicationLaunchStateCandidate == nil,
              plan.validation.changes.count == 1, let change = plan.validation.changes.first,
              change.identity == SettingIdentity(id: preferenceID, scope: plan.scope) else {
            throw PairingProtocolFailure.make(.invalidInput, scope: context.scope)
        }
        if case .set(let value) = change.action {
            guard let raw = value.stringValue, M10PairingProtocolValue(rawValue: raw)?.deviceProtocol != nil else {
                throw PairingProtocolFailure.make(.invalidInput, scope: context.scope)
            }
        }
        if plan.requiresExplicitAuthorization {
            guard let authorization = plan.authorization else {
                throw PairingProtocolFailure.make(.userRejected, scope: context.scope)
            }
            try authorization.validate(for: plan, at: wall.now())
        }
        guard !savingPreference else { throw PairingProtocolFailure.make(.unavailable, scope: context.scope) }
        savingPreference = true
        defer { savingPreference = false }
        let current = try await configuration.snapshot(plan.scope)
        guard current.id == plan.baseSnapshotID else {
            throw PairingProtocolFailure.make(.staleGeneration, scope: context.scope)
        }
        return try await configuration.apply(plan)
    }

    /// The caller confirms one exact M10 candidate already prepared for the intended generation.
    /// Load-only activation passes through this method regardless of which preference is saved.
    public func activate(_ candidate: PairingRecordRef, from expected: PairingProtocolOwnerView,
                         context: DeviceRequestContext) async throws -> PairingRecordRef {
        _ = try settingScope(for: context)
        guard !selecting else { throw PairingProtocolFailure.make(.unavailable, context) }
        selecting = true
        defer { selecting = false }

        guard expected.scope == context.scope,
              expected.available.contains(candidate.peer.protocolKind),
              let device = context.scope.deviceID else {
            throw PairingProtocolFailure.make(.staleGeneration, context)
        }
        try candidate.validate(expectedDevice: device, currentScope: context.scope,
                               currentGenerations: context.generations)
        let current = try await checkedOwner(context)
        guard current == expected else { throw PairingProtocolFailure.make(.staleGeneration, context) }
        if let selected = current.selected, selected.identity == candidate.identity {
            guard selected == candidate else { throw PairingProtocolFailure.make(.staleGeneration, context) }
            return selected
        }
        let (nextRevision, overflow) = current.revision.addingReportingOverflow(1)
        guard !overflow, candidate.status == .unverified,
              let nextPairing = context.generations.pairing,
              current.selected == nil || nextPairing.rawValue > (current.generations.pairing?.rawValue ?? 0),
              context.generations.device == current.generations.device || current.selected == nil else {
            throw PairingProtocolFailure.make(.staleGeneration, context)
        }

        let applied: PairingProtocolOwnerView
        do {
            applied = try await devices.activateProtocol(candidate, context: context, expectedSelectionRevision: current.revision)
        } catch let failure as Failure where failure.effectCertainty != .unknown && failure.effectCertainty != .partial {
            throw failure
        } catch {
            throw PairingProtocolFailure.make(.unknownOutcome, context)
        }
        // The owner supplies a durable readback. A committed selection survives observer cancellation.
        guard applied.scope == expected.scope, applied.revision == nextRevision,
              applied.generations == context.generations, let record = applied.selected,
              record.identity == candidate.identity, record.revision == candidate.revision,
              record.formatVersion == candidate.formatVersion, record.credential == candidate.credential,
              record.peer == candidate.peer, record.status == .authenticated else {
            throw PairingProtocolFailure.make(.unknownOutcome, context)
        }
        return record
    }

    private func checkedOwner(_ context: DeviceRequestContext) async throws -> PairingProtocolOwnerView {
        let observed: PairingProtocolOwnerView
        do { observed = try await devices.protocolSelection(context) }
        catch let failure as Failure { throw failure }
        catch { throw PairingProtocolFailure.make(error is CancellationError ? .cancelled : .unavailable, context) }
        try check(context)
        guard observed.scope == context.scope else { throw PairingProtocolFailure.make(.staleGeneration, context) }
        return observed
    }

    private func settingScope(for context: DeviceRequestContext) throws -> SettingScope {
        try check(context)
        let scope = try SettingScope(identity: context.scope)
        guard scope.kind == .device, context.generations.device != nil, context.generations.pairing != nil else {
            throw PairingProtocolFailure.make(.invalidInput, context)
        }
        return scope
    }

    private func check(_ context: DeviceRequestContext) throws {
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: monotonic.now())
    }
}

private enum PairingProtocolFailure {
    static func make(_ code: FailureCode, _ context: DeviceRequestContext? = nil, scope: Scope? = nil) -> Failure {
        let unknown = code == .unknownOutcome
        let cancelled = code == .cancelled
        return Failure(classification: FailureClassification(domain: cancelled ? .cancellation : .device,
            code: code, phase: unknown ? .committing : .validating, retry: unknown ? .afterReconciliation : .never,
            effectCertainty: unknown ? .unknown : (cancelled ? .cancelled : .unavailable),
            recoveryAction: unknown ? .reconcileEffect : .none),
            operationID: context?.operation.operationID, attemptID: context?.operation.attemptID,
            scope: context?.scope ?? scope)
    }
}
