import ByStoreDomain
import Foundation

/// Scoped M10 inspection supplies protected references and the owner-reconstructed reset state.
public struct PairingMaintenanceInventory: Equatable, Sendable, CustomDebugStringConvertible {
    public let selection: PairingProtocolOwnerView
    public let storeRevision: StoreRevision
    public let records: [PairingRecordRef]
    public let isPairingReset: Bool

    public init(selection: PairingProtocolOwnerView, storeRevision: StoreRevision, records: [PairingRecordRef],
                isPairingReset: Bool) throws {
        guard storeRevision.scope == selection.scope, storeRevision.generations == selection.generations,
              Set(records.map(\.identity)).count == records.count,
              records.allSatisfy({ $0.scope == selection.scope && $0.peer.deviceID == selection.scope.deviceID }),
              selection.selected.map(records.contains) ?? true else {
            throw PairingMaintenanceFailure.make(.integrityFailure, scope: selection.scope)
        }
        self.selection = selection
        self.storeRevision = storeRevision
        self.records = records.sorted {
            let lhs = ($0.identity.recordID.rawValue.uuidString, $0.identity.contentDigest.digest.hex)
            let rhs = ($1.identity.recordID.rawValue.uuidString, $1.identity.contentDigest.digest.hex)
            return lhs < rhs
        }
        self.isPairingReset = isPairingReset
    }

    public var debugDescription: String { "PairingMaintenanceInventory(<redacted>)" }
}

public struct PairingMaintenanceInspection: Sendable, CustomDebugStringConvertible {
    public let inventory: PairingMaintenanceInventory
    public let configurationID: ConfigSnapshotID
    fileprivate let suppressions: M10PairingFileEditSuppressions

    public func requiresEditWarning(for record: PairingRecordRef) -> Bool {
        !inventory.records.contains(record) || !suppressions.suppressesWarning(forContentSHA256: record.identity.contentDigest.digest.hex)
    }

    public var debugDescription: String { "PairingMaintenanceInspection(<redacted>)" }
}

/// The candidate stays in the existing protected-input adapter until the M10 importer claims it.
public struct PairingMaintenanceEdit: Sendable, CustomDebugStringConvertible {
    public let original: PairingRecordRef
    public let input: PairingInput
    public let context: DeviceRequestContext
    public let activation: DeviceRequestContext?
    public let warning: DecisionRequest?

    public init(original: PairingRecordRef, input: PairingInput, context: DeviceRequestContext,
                activation: DeviceRequestContext? = nil, warning: DecisionRequest? = nil) {
        self.original = original
        self.input = input
        self.context = context
        self.activation = activation
        self.warning = warning
    }

    public var debugDescription: String { "PairingMaintenanceEdit(<redacted>)" }
}

/// The M02 approval remains bound to its own preview, operation, scope and generation.
public struct PairingWarningApproval: Sendable {
    public let context: FrozenContext
    public let authorize: @Sendable (ChangePlan) async throws -> ConfigurationChangeAuthorization

    public init(context: FrozenContext, authorize: @escaping @Sendable (ChangePlan) async throws -> ConfigurationChangeAuthorization) {
        self.context = context
        self.authorize = authorize
    }
}

public enum PairingMaintenanceEditResult: Sendable, CustomDebugStringConvertible {
    case saved(PairingRecordRef, warning: Result<ConfigurationPlanApplyResult?, Failure>)
    case staged(PairingRecordRef, activationFailure: Failure)

    public var debugDescription: String { "PairingMaintenanceEditResult(<redacted>)" }
}

public struct PairingMaintenanceRemoval: Sendable, CustomDebugStringConvertible {
    public let record: PairingRecordRef
    public let context: DeviceRequestContext
    public let authorization: DeleteAuthorization

    public init(record: PairingRecordRef, context: DeviceRequestContext, authorization: DeleteAuthorization) {
        self.record = record
        self.context = context
        self.authorization = authorization
    }

    public var debugDescription: String { "PairingMaintenanceRemoval(<redacted>)" }
}

/// M10 creates this readback from its terminal retirement and the post-commit owner inventory.
public struct PairingMaintenanceRetirement: Sendable, CustomDebugStringConvertible {
    public let record: PairingRecordIdentity
    public let revision: UInt64
    public let operation: OperationIdentity
    public let authorizationID: UUID
    public let remaining: PairingMaintenanceInventory

    public init(record: PairingRecordIdentity, revision: UInt64, operation: OperationIdentity, authorizationID: UUID,
                remaining: PairingMaintenanceInventory) {
        self.record = record
        self.revision = revision
        self.operation = operation
        self.authorizationID = authorizationID
        self.remaining = remaining
    }

    public var debugDescription: String { "PairingMaintenanceRetirement(<redacted>)" }
}

public enum PairingMaintenanceResetResult: Sendable, CustomDebugStringConvertible {
    case completed([PairingMaintenanceRetirement])
    case interrupted(confirmed: [PairingMaintenanceRetirement], failure: Failure)

    public var debugDescription: String { "PairingMaintenanceResetResult(<redacted>)" }
}

public struct PairingMaintenanceExport: Sendable, CustomDebugStringConvertible {
    public let record: PairingRecordRef
    public let lease: ExportLease

    public init(record: PairingRecordRef, lease: ExportLease) {
        self.record = record
        self.lease = lease
    }

    public var debugDescription: String { "PairingMaintenanceExport(<redacted>)" }
}

/// Coordinates inspection and explicit edits, removals and transfers through existing owners.
/// M10 supplies bounded inventories, admits the exact recipient, and fences retirement at the
/// supplied owner revision. M17 remains the sole protected writer. M02 owns the warning plan.
public actor PairingInspectionEditAndRemoval {
    public typealias ReadOwner = @Sendable (DeviceRequestContext) async throws -> PairingMaintenanceInventory
    public typealias Retire = @Sendable (PairingMaintenanceRemoval, PairingMaintenanceInventory) async throws -> PairingMaintenanceRetirement
    public typealias IssueExport = @Sendable (PairingRecordRef, ExportProtection, UUID, DeviceRequestContext)
        async throws -> PairingMaintenanceExport
    public typealias RevokeExport = @Sendable (ExportLease) async throws -> Void

    private let configuration: ConfigurationService
    private let selection: PairingProtocolSelection
    private let importer: PairingFileImport
    private let readOwner: ReadOwner
    private let retire: Retire
    private let issueExport: IssueExport
    private let revokeExport: RevokeExport
    private let clock: any MonotonicClock
    private let wall: any ConfigurationWorkflowClock
    private let warningID: SettingID
    private var changing = false

    public init(configuration: ConfigurationService, selection: PairingProtocolSelection, importer: PairingFileImport,
                readOwner: @escaping ReadOwner, retire: @escaping Retire, issueExport: @escaping IssueExport,
                revokeExport: @escaping RevokeExport, clock: any MonotonicClock,
                wall: any ConfigurationWorkflowClock = SystemConfigurationWorkflowClock()) throws {
        self.configuration = configuration
        self.selection = selection
        self.importer = importer
        self.readOwner = readOwner
        self.retire = retire
        self.issueExport = issueExport
        self.revokeExport = revokeExport
        self.clock = clock
        self.wall = wall
        warningID = try SettingID(M10Settings.pairingFileSuppressionsSettingID)
    }

    public func inspect(_ context: DeviceRequestContext, expected: ConfigSnapshotID) async throws -> PairingMaintenanceInspection {
        let scope = try check(context)
        guard expected.scope == scope.identity else { throw PairingMaintenanceFailure.make(.staleGeneration, context) }
        let inventory = try await checkedInventory(context)
        let config = try await configuration.snapshot(scope)
        try check(context)
        guard config.id == expected, try await checkedInventory(context) == inventory else {
            throw PairingMaintenanceFailure.make(.staleGeneration, context)
        }
        let settings = try M10DeviceConnectivityConfiguration(snapshot: config, expectedScope: scope,
                                                               expectedRevision: expected.revision)
        return PairingMaintenanceInspection(inventory: inventory, configurationID: expected,
                                            suppressions: settings.pairingFileEditSuppressions)
    }

    /// The edit warning controls editor entry. Saving still requires the exact copied input and
    /// owner admission. When replacing an active record, activation has its own original attempt.
    public func edit(_ edit: PairingMaintenanceEdit, from expected: PairingMaintenanceInspection,
                     decisions: any DecisionPort, warningApproval: PairingWarningApproval) async throws -> PairingMaintenanceEditResult {
        try begin(edit.context)
        defer { changing = false }
        let original = edit.original
        let input = edit.input
        let context = edit.context
        let selected = expected.inventory.selection.selected == original

        guard original.scope == context.scope, expected.inventory.records.contains(original),
              input.context.scope == context.scope, input.context.operation == context.operation,
              input.context.deadline.instant <= context.deadline.instant, input.expectedPeer == original.peer.deviceID,
              input.protocolKind == original.peer.protocolKind,
              input.claimedDigest != original.identity.contentDigest,
              warningApproval.context.scope == context.scope,
              warningApproval.context.configurationRevision == expected.configurationID.revision,
              warningApproval.context.generations == input.context.generations,
              warningApproval.context.interactionPolicy == .foreground else {
            throw PairingMaintenanceFailure.make(.invalidInput, context)
        }
        if selected {
            guard let next = edit.activation, next.scope == context.scope,
                  next.generations == input.context.generations,
                  next.generations.device == context.generations.device,
                  (next.generations.pairing?.rawValue ?? 0) > (context.generations.pairing?.rawValue ?? 0),
                  next.operation.operationID == context.operation.operationID,
                  next.operation.attemptID != context.operation.attemptID,
                  next.deadline.instant <= context.deadline.instant else {
                throw PairingMaintenanceFailure.make(.invalidInput, context)
            }
        } else {
            guard edit.activation == nil, input.context.generations == context.generations else {
                throw PairingMaintenanceFailure.make(.invalidInput, context)
            }
        }

        try input.validate(expectedDevice: original.peer.deviceID, currentScope: context.scope,
                           currentGenerations: input.context.generations, at: clock.now())
        try await checkInspection(expected, context: context)
        if expected.requiresEditWarning(for: original) {
            guard let warning = edit.warning else { throw PairingMaintenanceFailure.make(.userRejected, context) }
            try await confirm(warning, decisions: decisions, context: context)
            try await checkInspection(expected, context: context)
        }

        let candidate: PairingRecordRef
        do {
            candidate = try await importer.run(input, expectedDevice: original.peer.deviceID)
        } catch {
            throw PairingMaintenanceFailure.admitted(error, context: input.context)
        }
        guard candidate.identity.recordID != original.identity.recordID, candidate.peer == original.peer else {
            throw PairingMaintenanceFailure.make(.unknownOutcome, input.context)
        }

        let saved: PairingRecordRef
        let savedContext: DeviceRequestContext
        if let activation = edit.activation {
            do {
                saved = try await selection.activate(candidate, from: expected.inventory.selection, context: activation)
                savedContext = activation
            } catch {
                return .staged(candidate, activationFailure: PairingMaintenanceFailure.admitted(error, context: activation))
            }
        } else {
            saved = candidate
            savedContext = input.context
        }
        do {
            let result = try await writeSuppression(for: saved, context: savedContext,
                                                    expected: expected.configurationID, approval: warningApproval)
            return .saved(saved, warning: .success(result))
        } catch {
            let failure = (error as? Failure) ?? PairingMaintenanceFailure.make(.backendFailure, savedContext)
            return .saved(saved, warning: .failure(failure))
        }
    }

    public func suppressWarning(for record: PairingRecordRef, in context: DeviceRequestContext,
                                expected: ConfigSnapshotID, approval: PairingWarningApproval) async throws
        -> ConfigurationPlanApplyResult?
    {
        try begin(context)
        defer { changing = false }
        return try await writeSuppression(for: record, context: context, expected: expected, approval: approval)
    }

    public func export(_ record: PairingRecordRef, from expected: PairingMaintenanceInventory,
                       protection: ExportProtection, handoffID: UUID, context: DeviceRequestContext) async throws -> ExportLease {
        try begin(context)
        defer { changing = false }
        guard expected.records.contains(record), record.scope == context.scope,
              record.generations == context.generations, record.status != .invalid,
              protection.owner == .pairing, protection.purpose == .pairingExport, protection.format == .pairingRecord,
              protection.mode == .encrypted else {
            throw PairingMaintenanceFailure.make(.invalidInput, context)
        }
        try protection.validate(operation: context.operation, scope: context.scope,
                                generations: context.generations, at: clock.now())
        guard try await checkedInventory(context) == expected else {
            throw PairingMaintenanceFailure.make(.staleGeneration, context)
        }
        try protection.validate(operation: context.operation, scope: context.scope,
                                generations: context.generations, at: clock.now())
        let issued: PairingMaintenanceExport
        do {
            issued = try await issueExport(record, protection, handoffID, context)
        } catch {
            throw PairingMaintenanceFailure.admitted(error, context: context)
        }
        let lease = issued.lease
        do {
            try check(context)
            guard issued.record == record, lease.deadline.instant <= context.deadline.instant else {
                throw PairingMaintenanceFailure.make(.integrityFailure, context)
            }
            guard try await checkedInventory(context) == expected else {
                throw PairingMaintenanceFailure.make(.staleGeneration, context)
            }
            try lease.validate(owner: .pairing, protection: protection, handoffID: handoffID,
                               operation: context.operation, scope: context.scope,
                               generations: context.generations, at: clock.now())
            return lease
        } catch {
            if lease.owner == .pairing, lease.operation == context.operation, lease.scope == context.scope,
               lease.generations == context.generations, lease.handoffID == handoffID {
                let revoke = revokeExport
                _ = try? await Task.detached { try await revoke(lease) }.value
            }
            throw error
        }
    }

    public func remove(_ removal: PairingMaintenanceRemoval, from expected: PairingMaintenanceInventory,
                       inspectionContext: DeviceRequestContext) async throws -> PairingMaintenanceRetirement {
        try begin(inspectionContext)
        defer { changing = false }
        guard try await checkedInventory(inspectionContext) == expected else {
            throw PairingMaintenanceFailure.make(.staleGeneration, inspectionContext)
        }
        return try await retireExact(removal, from: expected)
    }

    /// Every removal has separate exact authorization. A partial reset returns its terminal
    /// receipts and original failure, allowing M10 to reconcile without rewriting other owners.
    public func reset(_ removals: [PairingMaintenanceRemoval], from expected: PairingMaintenanceInventory,
                      inspectionContext: DeviceRequestContext) async throws -> PairingMaintenanceResetResult {
        try begin(inspectionContext)
        defer { changing = false }
        guard try await checkedInventory(inspectionContext) == expected,
              Set(removals.map(\.record)) == Set(expected.records),
              removals.count == expected.records.count,
              Set(removals.map(\.context.operation.attemptID)).count == removals.count,
              Set(removals.map(\.authorization.id)).count == removals.count else {
            throw PairingMaintenanceFailure.make(.staleGeneration, inspectionContext)
        }
        for item in removals { try validate(item, in: expected) }
        var current = expected
        var confirmed: [PairingMaintenanceRetirement] = []
        for removal in removals {
            do {
                let result = try await retireExact(removal, from: current)
                confirmed.append(result)
                current = result.remaining
            } catch {
                let failure = (error as? Failure) ?? PairingMaintenanceFailure.make(.unknownOutcome, removal.context)
                return .interrupted(confirmed: confirmed, failure: failure)
            }
        }
        guard current.records.isEmpty, current.selection.selected == nil, current.isPairingReset else {
            return .interrupted(confirmed: confirmed, failure: PairingMaintenanceFailure.make(.unknownOutcome, inspectionContext))
        }
        return .completed(confirmed)
    }

    private func writeSuppression(for record: PairingRecordRef, context: DeviceRequestContext, expected: ConfigSnapshotID,
                                  approval: PairingWarningApproval) async throws
        -> ConfigurationPlanApplyResult?
    {
        let scope = try check(context)
        let frozen = approval.context
        guard record.scope == context.scope, record.generations == context.generations,
              expected.scope == context.scope, frozen.scope == context.scope,
              frozen.generations == context.generations, frozen.configurationRevision == expected.revision,
              frozen.interactionPolicy == .foreground else {
            throw PairingMaintenanceFailure.make(.staleGeneration, context)
        }
        let inventory = try await checkedInventory(context)
        guard inventory.records.contains(record) else { throw PairingMaintenanceFailure.make(.staleGeneration, context) }
        let snapshot = try await configuration.snapshot(scope)
        try check(context)
        guard snapshot.id == expected else { throw PairingMaintenanceFailure.make(.staleGeneration, context) }
        let configuration = try M10DeviceConnectivityConfiguration(snapshot: snapshot, expectedScope: scope,
                                                                   expectedRevision: expected.revision)
        let hash = record.identity.contentDigest.digest.hex
        guard !configuration.pairingFileEditSuppressions.suppressesWarning(forContentSHA256: hash) else { return nil }
        var entries = configuration.pairingFileEditSuppressions.value.entries.filter { $0.key != hash }
        entries.append(try SettingMapEntry(key: hash, value: "true"))
        let map = try SettingStringMap(entries: entries)
        let change = SettingChange.set(SettingValue(stringMap: map), for: SettingIdentity(id: warningID, scope: scope))
        let draft = try ConfigDraft(scope: scope, baseSnapshotID: expected, context: frozen, changes: [change])
        let preview = try await self.configuration.preview(draft, expectedRevision: expected.revision.rawValue)
        try check(context)
        guard preview.baseSnapshotID == expected, preview.validation.context == frozen, preview.validation.changes == [change],
              preview.importCandidate == nil, preview.validation.providerRegistryCandidate == nil,
              preview.validation.applicationLaunchStateCandidate == nil else {
            throw PairingMaintenanceFailure.make(.integrityFailure, context)
        }
        let authorization = try await approval.authorize(preview)
        try check(context)
        guard try await checkedInventory(context) == inventory else {
            throw PairingMaintenanceFailure.make(.staleGeneration, context)
        }
        let plan = try preview.authorizing(authorization, at: wall.now())
        return try await self.configuration.apply(plan)
    }

    private func retireExact(_ removal: PairingMaintenanceRemoval, from expected: PairingMaintenanceInventory)
        async throws -> PairingMaintenanceRetirement
    {
        try validate(removal, in: expected)
        let retired: PairingMaintenanceRetirement
        do { retired = try await retire(removal, expected) }
        catch { throw PairingMaintenanceFailure.admitted(error, context: removal.context) }
        let record = removal.record
        let clearsSelection = expected.selection.selected == record
        let selected = clearsSelection ? nil : expected.selection.selected
        let (ownerRevision, overflow) = expected.selection.revision.addingReportingOverflow(clearsSelection ? 1 : 0)
        let prior = expected.storeRevision
        let observed = retired.remaining.storeRevision
        let sameGeneration = removal.context.generations == prior.generations
        guard retired.record == record.identity, retired.revision == record.revision,
              retired.operation == removal.context.operation, retired.authorizationID == removal.authorization.id,
              !overflow, retired.remaining.selection.revision == ownerRevision, retired.remaining.selection.selected == selected,
              observed.schemaID == prior.schemaID, observed.schemaVersion == prior.schemaVersion,
              observed.scope == prior.scope, observed.generations == prior.generations,
              sameGeneration ? observed.value > prior.value : observed.value >= prior.value,
              retired.remaining.records == expected.records.filter({ $0.identity != record.identity }) else {
            throw PairingMaintenanceFailure.make(.unknownOutcome, removal.context)
        }
        return retired
    }

    private func validate(_ removal: PairingMaintenanceRemoval, in expected: PairingMaintenanceInventory) throws {
        let record = removal.record
        let context = removal.context
        try check(context)
        guard expected.selection.scope == context.scope, expected.records.contains(record),
              record.scope == context.scope, record.generations == context.generations,
              removal.authorization.deadline.instant <= context.deadline.instant else {
            throw PairingMaintenanceFailure.make(.staleGeneration, context)
        }
        try removal.authorization.validate(target: .pairing(record.identity, expectedRevision: record.revision),
            currentRevision: record.revision, owner: .pairing, operation: context.operation, scope: context.scope,
            generations: context.generations, at: clock.now())
    }

    private func confirm(_ warning: DecisionRequest, decisions: any DecisionPort, context: DeviceRequestContext) async throws {
        guard warning.operationID == context.operation.operationID, warning.attemptID == context.operation.attemptID,
              warning.generations == context.generations, warning.deadline.instant <= context.deadline.instant else {
            throw PairingMaintenanceFailure.make(.staleGeneration, context)
        }
        let answer = try await decisions.request(warning, interaction: .foreground)
        try check(context)
        let live = DecisionValidationContext(operationID: context.operation.operationID, attemptID: context.operation.attemptID,
                                             generations: context.generations)
        do {
            guard try warning.validate(answer, in: live, at: clock.now()) == .approve else {
                throw PairingMaintenanceFailure.make(.userRejected, context)
            }
        } catch let error as DecisionValidationError {
            throw PairingMaintenanceFailure.make(error == .expired ? .deadlineExceeded : .staleGeneration, context)
        }
    }

    private func checkedInventory(_ context: DeviceRequestContext) async throws -> PairingMaintenanceInventory {
        try check(context)
        let owner = try await readOwner(context)
        try check(context)
        guard owner.selection.scope == context.scope, owner.selection.generations == context.generations else {
            throw PairingMaintenanceFailure.make(.staleGeneration, context)
        }
        return owner
    }

    private func checkInspection(_ expected: PairingMaintenanceInspection, context: DeviceRequestContext) async throws {
        let observed = try await inspect(context, expected: expected.configurationID)
        guard observed.inventory == expected.inventory else { throw PairingMaintenanceFailure.make(.staleGeneration, context) }
    }

    @discardableResult
    private func check(_ context: DeviceRequestContext) throws -> SettingScope {
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        let scope = try SettingScope(identity: context.scope)
        guard scope.kind == .device, context.generations.device != nil, context.generations.pairing != nil else {
            throw PairingMaintenanceFailure.make(.invalidInput, context)
        }
        return scope
    }

    private func begin(_ context: DeviceRequestContext) throws {
        try check(context)
        guard !changing else { throw PairingMaintenanceFailure.make(.unavailable, context) }
        changing = true
    }
}

private enum PairingMaintenanceFailure {
    static func make(_ code: FailureCode, _ context: DeviceRequestContext? = nil, scope: Scope? = nil) -> Failure {
        let unknown = code == .unknownOutcome
        let cancelled = code == .cancelled || code == .userRejected
        return Failure(classification: .init(domain: code == .cancelled ? .cancellation : .device,
            code: code, phase: unknown ? .committing : .validating, retry: unknown ? .afterReconciliation : .never,
            effectCertainty: unknown ? .unknown : cancelled ? .cancelled : .unavailable,
            recoveryAction: unknown ? .reconcileEffect : .none),
            operationID: context?.operation.operationID, attemptID: context?.operation.attemptID, scope: context?.scope ?? scope)
    }

    static func admitted(_ error: Error, context: DeviceRequestContext) -> Failure {
        guard let failure = error as? Failure, failure.operationID == context.operation.operationID,
              failure.attemptID == context.operation.attemptID, failure.scope == context.scope,
              failure.effectCertainty != .confirmed else {
            return make(.unknownOutcome, context)
        }
        return failure
    }
}
