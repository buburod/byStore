@_spi(BoundedInput) import ByStoreDomain
import Foundation

/// A reviewed portable document contains only its declared preference leaves and an optional
/// complete public registry. It carries no private scope identifiers or operational authority.
public struct ConfigurationPreferencesExport: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let bytes: Data
    public let settingIDs: [SettingID]
    public let includesProviderRegistry: Bool
    public let excludedCompatibilityEntryCount: Int

    public var description: String { "ConfigurationPreferencesExport(<redacted>)" }
    public var debugDescription: String { description }
}

/// One M02 review session. Read and preview use the existing configuration owner, and all
/// mutations cross its ordinary CAS and owner-transition path after one exact approval.
public actor ConfigurationImportExportReset {
    public enum Request: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case importProtectedArtifact(ArtifactRef)
        case importPreferences(Data)
        case exportPreferences(settingIDs: [SettingID], includeProviderRegistry: Bool)
        case reset(settingIDs: [SettingID], clearProviderRegistry: Bool)

        public var description: String { "ConfigurationImportExportReset.Request(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Preview: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let decision: DecisionRequest
        public let baseSnapshotID: ConfigSnapshotID
        public let settingIDs: [SettingID]
        public let changesProviderRegistry: Bool
        public let exportsProviderRegistry: Bool

        public var description: String { "ConfigurationImportExportReset.Preview(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Result: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case saved(ConfigurationPlanApplyResult)
        case exported(ConfigurationPreferencesExport)

        public var description: String { "ConfigurationImportExportReset.Result(<redacted>)" }
        public var debugDescription: String { description }
    }

    private enum Prepared: Sendable {
        case change(ChangePlan)
        case export(ConfigurationPreferencesExport, ChangePlan)
    }

    private struct Pending: Sendable {
        let preview: Preview
        let scope: SettingScope
        let context: FrozenContext
        let prepared: Prepared
    }

    private let configuration: ConfigurationService
    private let schema: SettingSchema
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date
    private var pending: Pending?
    private var inProgress = false

    public init(configuration: ConfigurationService, schema: SettingSchema,
                clock: any MonotonicClock, wallClock: @escaping @Sendable () -> Date = { Date() }) {
        self.configuration = configuration
        self.schema = schema
        self.clock = clock
        self.wallClock = wallClock
    }

    public func preview(_ request: Request, scope: SettingScope, expected: ConfigSnapshotID,
                        context: FrozenContext, attemptID: AttemptID, deadline: MonotonicDeadline) async throws -> Preview {
        try check(context, deadline: deadline)
        guard !inProgress else { throw failure(.unavailable, context) }
        guard context.interactionPolicy == .foreground else { throw failure(.userRejected, context) }
        guard expected.scope == scope.identity, context.scope == scope.identity,
              context.configurationRevision == expected.revision else { throw failure(.staleGeneration, context) }

        inProgress = true
        defer { inProgress = false }
        let current = try await snapshot(scope: scope, expected: expected, context: context, deadline: deadline)
        let prepared: Prepared
        do {
            switch request {
            case .importProtectedArtifact(let artifact):
                let plan = try await configuration.importCandidate(artifact, scope: scope)
                guard plan.scope == scope, plan.baseSnapshotID == expected, plan.importCandidate?.artifact == artifact,
                      plan.validation.context.operationID == context.operationID,
                      plan.validation.context.generations == context.generations else { throw failure(.staleGeneration, context) }
                prepared = .change(plan)
            case .importPreferences(let bytes):
                prepared = .change(try await planFromDocument(bytes, current: current, context: context))
            case .exportPreferences(let settingIDs, let includeRegistry):
                let document = try makeExport(settingIDs, includeRegistry: includeRegistry, current: current, context: context)
                let reviewed = try await planFromDocument(document.bytes, current: current, context: context)
                prepared = .export(document, reviewed)
            case .reset(let settingIDs, let clearRegistry):
                let descriptors = try selectedDescriptors(settingIDs, scope: scope, context: context)
                let edits = descriptors.map { SettingChange.reset(.init(id: $0.id, scope: scope)) }
                prepared = .change(try await plan(edits, registry: clearRegistry ? .empty : nil, current: current, context: context))
            }
        } catch { throw normalized(error, context, phase: .validating) }
        try check(context, deadline: deadline)

        let decision = try DecisionRequest(id: .init(UUID()), operationID: context.operationID, attemptID: attemptID,
            generations: context.generations, deadline: deadline, choices: [.approve, .reject])
        let preview: Preview
        switch prepared {
        case .change(let plan):
            preview = Preview(decision: decision, baseSnapshotID: expected,
                settingIDs: plan.validation.changes.map(\.identity.id),
                changesProviderRegistry: plan.providerRegistryCandidate != nil, exportsProviderRegistry: false)
        case .export(let document, _):
            preview = Preview(decision: decision, baseSnapshotID: expected, settingIDs: document.settingIDs,
                changesProviderRegistry: false, exportsProviderRegistry: document.includesProviderRegistry)
        }
        pending = Pending(preview: preview, scope: scope, context: context, prepared: prepared)
        return preview
    }

    public func confirm(_ answer: DecisionAnswer) async throws -> Result {
        guard !inProgress else { throw failure(.unavailable, nil) }
        guard let pending, answer.requestID == pending.preview.decision.id else {
            throw failure(.staleGeneration, nil)
        }
        let context = pending.context
        let decision = pending.preview.decision
        try check(context, deadline: decision.deadline)
        let validation = DecisionValidationContext(operationID: context.operationID,
            attemptID: decision.attemptID, generations: context.generations)
        let choice: DecisionChoice
        do { choice = try decision.validate(answer, in: validation, at: clock.now()) }
        catch { throw failure(.staleGeneration, context) }

        // Consume before suspending. An unknown or partial apply is resolved by the original owner.
        self.pending = nil
        guard choice == .approve else { throw failure(.userRejected, context) }
        inProgress = true
        defer { inProgress = false }
        let current = try await snapshot(scope: pending.scope, expected: pending.preview.baseSnapshotID,
                                         context: context, deadline: decision.deadline)
        switch pending.prepared {
        case .export(let exported, let reviewed):
            // A save-free preview uses the existing owner generation fence immediately before
            // handing off the reviewed revision. A logical-scope read alone is insufficient.
            do {
                _ = try await plan(reviewed.validation.changes, registry: reviewed.providerRegistryCandidate,
                                   current: current, context: context)
                try check(context, deadline: decision.deadline)
                return .exported(exported)
            } catch { throw normalized(error, context, phase: .validating) }
        case .change(let plan):
            do {
                let ready: ChangePlan
                if plan.requiresExplicitAuthorization {
                    let approval = try ConfigurationChangeAuthorization(plan: plan, request: decision, answer: answer,
                        validationContext: validation, at: clock.now(), expiresAt: plan.validation.context.deadline.instant)
                    ready = try plan.authorizing(approval, at: wallClock())
                } else {
                    ready = plan
                }
                try check(context, deadline: decision.deadline)
                return .saved(try await configuration.apply(ready))
            } catch { throw normalized(error, context, phase: .committing) }
        }
    }

    private func snapshot(scope: SettingScope, expected: ConfigSnapshotID,
                          context: FrozenContext, deadline: MonotonicDeadline) async throws -> ConfigSnapshot {
        try check(context, deadline: deadline)
        let snapshot: ConfigSnapshot
        do { snapshot = try await configuration.snapshot(scope) }
        catch { throw normalized(error, context, phase: .observing) }
        try check(context, deadline: deadline)
        guard snapshot.scope == scope, snapshot.id == expected else { throw failure(.staleGeneration, context) }
        return snapshot
    }

    private func check(_ context: FrozenContext, deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled, context) }
        guard !deadline.isExpired(at: clock.now()), !context.isExpired(at: wallClock()) else {
            throw failure(.deadlineExceeded, context)
        }
    }

    private func plan(_ changes: [SettingChange], registry: ProviderRegistrySnapshot?,
                      current: ConfigSnapshot, context: FrozenContext) async throws -> ChangePlan {
        let draft = try ConfigDraft(scope: current.scope, baseSnapshotID: current.id, context: context,
                                    changes: changes, providerRegistry: registry)
        let checked = try await configuration.preview(draft, expectedRevision: current.revision.rawValue)
        guard checked.scope == current.scope, checked.baseSnapshotID == current.id,
              checked.validation.context == context, checked.importCandidate == nil,
              Set(checked.validation.changes) == Set(draft.changes), checked.providerRegistryCandidate == registry else {
            throw failure(.integrityFailure, context)
        }
        return checked
    }

    private func planFromDocument(_ bytes: Data, current: ConfigSnapshot, context: FrozenContext) async throws -> ChangePlan {
        let document = try Self.decode(bytes)
        guard document.scope == current.scope.kind else { throw failure(.staleGeneration, context) }
        var changes: [SettingChange] = []
        var ids: Set<SettingID> = []
        for entry in document.entries {
            guard let match = schema.registry.resolve(entry.identifier), ids.insert(match.id).inserted else {
                throw failure(.invalidInput, context)
            }
            let descriptor = try selectedDescriptors([match.id], scope: current.scope, context: context)[0]
            guard !descriptor.isSensitive else { throw failure(.userRejected, context) }
            let identity = SettingIdentity(id: match.id, scope: current.scope)
            switch entry.action {
            case .reset: changes.append(.reset(identity))
            case .set(let value):
                changes.append(.init(identity: identity, action: .set(try value.settingValue())))
            }
        }
        let registry: ProviderRegistrySnapshot?
        if let rows = document.providerRegistry {
            guard current.scope.kind == .global else { throw failure(.staleGeneration, context) }
            registry = try ProviderRegistrySnapshot(entries: rows.map { try $0.entry() })
            if let registry { _ = try ProviderSettings.ordinaryRegistryExport(registry) }
        } else {
            registry = nil
        }
        return try await plan(changes, registry: registry, current: current, context: context)
    }

    private func makeExport(_ fields: [SettingID], includeRegistry: Bool, current: ConfigSnapshot,
                            context: FrozenContext) throws -> ConfigurationPreferencesExport {
        let descriptors = try selectedDescriptors(fields, scope: current.scope, context: context)
        guard !descriptors.isEmpty || includeRegistry else { throw failure(.invalidInput, context) }
        let entries = try descriptors.map { descriptor -> SettingCandidateEntry in
            guard !descriptor.isSensitive else { throw failure(.userRejected, context) }
            let id = descriptor.id.rawValue
            if let saved = current.setting(descriptor.id) {
                return try .init(identifier: id, value: SettingCandidateValue(settingValue: saved.value))
            }
            return try .reset(id)
        }

        let rows: [RegistryRow]?
        if includeRegistry {
            guard current.scope.kind == .global, let registry = current.providerRegistry else {
                throw failure(.invalidInput, context)
            }
            // Use M04's public-document admission on the complete list before encoding any row.
            _ = try ProviderSettings.ordinaryRegistryExport(registry)
            rows = registry.entries.map(RegistryRow.init)
        } else {
            rows = nil
        }
        let document = PreferencesDocument(schemaVersion: ConfigurationCandidate.currentSchemaVersion,
            scope: current.scope.kind, entries: entries, providerRegistry: rows)
        let bytes = try Self.encode(document)
        return ConfigurationPreferencesExport(bytes: bytes, settingIDs: descriptors.map(\.id),
            includesProviderRegistry: includeRegistry, excludedCompatibilityEntryCount: current.compatibilityEntries.count)
    }

    private func selectedDescriptors(_ fields: [SettingID], scope: SettingScope,
                                     context: FrozenContext) throws -> [SettingDescriptor] {
        guard fields.count <= ConfigurationCandidate.maximumEntries, Set(fields).count == fields.count else {
            throw failure(.invalidInput, context)
        }
        return try fields.sorted { $0.rawValue < $1.rawValue }.map { id in
            guard let descriptor = schema.registry.descriptor(for: id), descriptor.scopes.contains(scope.kind),
                  descriptor.writer == .configuration else { throw failure(.invalidInput, context) }
            return descriptor
        }
    }

    private static let maximumDocumentBytes = Int(ConfigurationArtifactReadRequest.maximumCandidateBytes)

    private static func encode(_ document: PreferencesDocument) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(document)
        guard bytes.count <= maximumDocumentBytes else { throw Self.badDocument() }
        return bytes
    }

    private static func decode(_ data: Data) throws -> PreferencesDocument {
        guard BoundedJSONMembers.accepts(data, maximumBytes: maximumDocumentBytes,
                maximumArrayCount: ConfigurationCandidate.maximumEntries, maximumMembers: maximumDocumentBytes),
              let document = try? JSONDecoder().decode(PreferencesDocument.self, from: data),
              document.schemaVersion == ConfigurationCandidate.currentSchemaVersion,
              document.entries.count <= ConfigurationCandidate.maximumEntries,
              document.providerRegistry.map({ $0.count <= ProviderRegistrySnapshot.maximumEntries }) ?? true,
              let sourceObject = try? JSONSerialization.jsonObject(with: data) as? NSDictionary,
              let knownObject = try? JSONSerialization.jsonObject(with: encode(document)) as? NSDictionary,
              sourceObject == knownObject else { throw badDocument() }
        return document
    }

    private func normalized(_ error: Error, _ context: FrozenContext, phase: FailurePhase) -> Failure {
        Failure.normalized(error, as: .init(domain: .configuration, code: .unavailable, phase: phase,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none), operationID: context.operationID, scope: context.scope)
    }

    private func failure(_ code: FailureCode, _ context: FrozenContext?) -> Failure {
        Failure(classification: .init(domain: .configuration, code: code, phase: .validating, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none), operationID: context?.operationID, scope: context?.scope)
    }

    private static func badDocument() -> Failure {
        Failure(classification: .init(domain: .configuration, code: .invalidInput, phase: .validating, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none))
    }
}

/// P17 portable preferences. Values and reset actions are the existing typed CFG-v1 entries.
private struct PreferencesDocument: Codable {
    let schemaVersion: UInt32
    let scope: SettingScopeKind
    let entries: [SettingCandidateEntry]
    let providerRegistry: [RegistryRow]?
}

private struct RegistryRow: Codable {
    let id: UUID
    let name: String
    let address: String
    let isHidden: Bool

    init(_ entry: ProviderRegistryEntry) {
        id = entry.id
        name = entry.name
        address = entry.endpoint.canonicalASCII
        isHidden = entry.isHidden
    }

    func entry() throws -> ProviderRegistryEntry {
        try .init(id: id, name: name, endpoint: ProviderRegistryEndpoint(address), isHidden: isHidden)
    }
}
