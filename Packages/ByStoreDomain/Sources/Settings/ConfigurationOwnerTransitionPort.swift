import Foundation

/// The exact owner-scoped action set selected by M02 for one immutable ChangePlan.
/// Values contain validated changes only; diagnostic descriptions never reveal their values.
public struct ConfigurationOwnerChangeRequest: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let idempotencyKey: UUID
    public let owner: ConfigurationModule
    public let scope: SettingScope
    public let baseSnapshotID: ConfigSnapshotID
    public let targetSnapshotID: ConfigSnapshotID
    public let context: FrozenContext
    public let changes: [SettingChange]
    /// Typed SET-111..113 candidate delivered only to M04's owner port. It does not select or
    /// activate a provider; M04 remains responsible for endpoint consent and activation.
    public let providerRegistryCandidate: ProviderRegistrySnapshot?
    public let providerRegistryDiff: ProviderRegistryDiff?
    public let effects: Set<ConfigurationEffect>
    public let transitions: Set<ConfigurationTransitionRequirement>

    public init(
        idempotencyKey: UUID,
        owner: ConfigurationModule,
        scope: SettingScope,
        baseSnapshotID: ConfigSnapshotID,
        targetSnapshotID: ConfigSnapshotID,
        context: FrozenContext,
        changes: [SettingChange],
        providerRegistryCandidate: ProviderRegistrySnapshot? = nil,
        providerRegistryDiff: ProviderRegistryDiff? = nil,
        effects: Set<ConfigurationEffect>,
        transitions: Set<ConfigurationTransitionRequirement>
    ) throws {
        let expectedRevision = try? baseSnapshotID.revision.successor()
        let identities = changes.map(\.identity)
        guard idempotencyKey.uuidString != "00000000-0000-0000-0000-000000000000",
              scope.identity == baseSnapshotID.scope,
              scope.identity == targetSnapshotID.scope,
              baseSnapshotID.schemaVersion > 0,
              baseSnapshotID.schemaVersion == targetSnapshotID.schemaVersion,
              expectedRevision == targetSnapshotID.revision,
              context.scope == scope.identity,
              context.configurationRevision == baseSnapshotID.revision,
              (!changes.isEmpty || providerRegistryCandidate != nil),
              changes.count <= ConfigDraft.maximumChanges,
              changes.allSatisfy({ $0.identity.scope == scope }),
              Set(identities).count == identities.count,
              providerRegistryCandidate == nil || (scope.kind == .global && owner == .anisette),
              (providerRegistryCandidate == nil) == (providerRegistryDiff == nil),
              !effects.isEmpty,
              !transitions.isEmpty else {
            throw Self.failure(scope: scope)
        }
        self.idempotencyKey = idempotencyKey
        self.owner = owner
        self.scope = scope
        self.baseSnapshotID = baseSnapshotID
        self.targetSnapshotID = targetSnapshotID
        self.context = context
        self.changes = changes
        self.providerRegistryCandidate = providerRegistryCandidate
        self.providerRegistryDiff = providerRegistryDiff
        self.effects = effects
        self.transitions = transitions
    }

    public var description: String { "ConfigurationOwnerChangeRequest(<redacted>)" }
    public var debugDescription: String { description }

    private static func failure(scope: SettingScope) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .configuration,
                code: .invalidInput,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .repairConfiguration
            ),
            scope: scope.identity
        )
    }
}

/// Original business owners implement these operations. `drain` first stops admitting work that
/// would capture the base revision, then waits for existing borrowers of that revision to finish;
/// it must retain native resources until those borrowers have drained. Methods must be idempotent
/// for a given request key and reconcile unknown outcomes rather than blindly repeating a
/// non-idempotent effect. Acknowledgements from apply/restart are not proof of activation; only an
/// exact `reprobe` observation can establish an active revision. Calls are not isolated by scope:
/// the single composed M02 `ConfigurationService` coordinates transition sequences by registered
/// owner module across scopes. Other callers of an owner adapter must apply their own coordination.
public protocol ConfigurationOwnerTransitionPort: Sendable {
    func drain(_ request: ConfigurationOwnerChangeRequest) async throws
    func apply(_ request: ConfigurationOwnerChangeRequest) async throws
    func restart(_ request: ConfigurationOwnerChangeRequest) async throws
    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation
}
