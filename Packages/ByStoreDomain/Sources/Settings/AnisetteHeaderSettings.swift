import Foundation

/// A header edit or read is bound to the exact M02 snapshot and M04 provider generation.
public struct AnisetteHeaderRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let provider: ProviderScope
    public let scope: SettingScope
    public let settingsID: ConfigSnapshotID
    public let context: FrozenContext
    public let deadline: MonotonicDeadline

    public init(
        provider: ProviderScope, scope: SettingScope, settingsID: ConfigSnapshotID,
        context: FrozenContext, deadline: MonotonicDeadline
    ) throws {
        guard scope.kind == .accountProvider, scope.providerID == provider.providerID,
              scope.identity == (try provider.protectedStorageScope()), settingsID.scope == scope.identity,
              settingsID.schemaVersion == SettingSchema.v1Version, context.scope == scope.identity,
              context.configurationRevision == settingsID.revision, context.generations.account != nil else {
            throw AnisetteContractFailure.stale(scope: provider)
        }
        self.provider = provider
        self.scope = scope
        self.settingsID = settingsID
        self.context = context
        self.deadline = deadline
    }

    public var description: String { "AnisetteHeaderRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// Current M04-approved base metadata. This crosses no authentication lease or proof boundary.
public struct AnisetteHeaderBase: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let provider: ProviderScope
    public let settingsID: ConfigSnapshotID
    public let generations: ContextGenerations
    public let values: ProviderHeaderOverrides

    public init(
        provider: ProviderScope, settingsID: ConfigSnapshotID, generations: ContextGenerations,
        values: ProviderHeaderOverrides
    ) {
        self.provider = provider
        self.settingsID = settingsID
        self.generations = generations
        self.values = values
    }

    public var description: String { "AnisetteHeaderBase(<redacted>)" }
    public var debugDescription: String { description }
}

/// M04 distinguishes the base for a new job from its approved saved profile. Reading a
/// saved profile does not require the service to be online and cannot admit a job.
public protocol AnisetteHeaderBaseReader: Sendable {
    func activeHeaderBase(for request: AnisetteHeaderRequest) async throws -> AnisetteHeaderBase?
    func approvedHeaderBase(for request: AnisetteHeaderRequest) async throws -> AnisetteHeaderBase?
}

/// The metadata inherited by one newly admitted job. Existing jobs keep their captured value.
public struct FrozenAnisetteHeaderSettings: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let request: AnisetteHeaderRequest
    public let values: ProviderHeaderOverrides

    fileprivate init(request: AnisetteHeaderRequest, values: ProviderHeaderOverrides) {
        self.request = request
        self.values = values
    }

    public var description: String { "FrozenAnisetteHeaderSettings(<redacted>)" }
    public var debugDescription: String { description }
}

@_spi(ProviderRegistryTransfer) public protocol ProtectedAnisetteHeaderTransfer: Sendable {
    func prepareHeaderExport(
        _ request: AnisetteHeaderRequest, operation: OperationIdentity, protection: ExportProtection
    ) async throws -> ExportLease
}

/// Reads exclusively through M02's complete-snapshot validation contract.
@_spi(ProviderRegistryTransfer) public enum AnisetteHeaderSettings {
    /// Allows the escaped JSON representation of nine individually bounded strings.
    public static let maximumJSONBytes = 262_144

    public static func settingID(for field: ProviderOverrideField) throws -> SettingID {
        let setting = switch field {
        case .clientInfo: "SET-012"
        case .userAgent: "SET-013"
        case .customDeviceID: "SET-014"
        case .customLocalUserID: "SET-015"
        case .customLocale: "SET-016"
        case .customTimeZone: "SET-017"
        case .customXcodeVersion: "SET-018"
        case .customSerialNumber: "SET-019"
        case .customRoutingInfo: "SET-020"
        }
        return try SettingID(setting)
    }

    private static func currentSnapshot(
        for request: AnisetteHeaderRequest, configuration: any ConfigurationPort,
        clock: any MonotonicClock, wallClock: @Sendable () -> Date
    ) async throws -> ConfigSnapshot {
        try check(request, clock: clock, now: wallClock())
        let snapshot: ConfigSnapshot
        do {
            snapshot = try await configuration.snapshot(request.scope)
        } catch {
            throw normalize(error, request: request)
        }
        try check(request, clock: clock, now: wallClock())
        guard snapshot.id == request.settingsID, snapshot.scope == request.scope else {
            throw AnisetteContractFailure.stale(scope: request.provider)
        }
        return snapshot
    }

    public static func freeze(
        _ request: AnisetteHeaderRequest, configuration: any ConfigurationPort,
        owner: any AnisetteHeaderBaseReader, clock: any MonotonicClock, wallClock: @Sendable () -> Date
    ) async throws -> FrozenAnisetteHeaderSettings {
        let snapshot = try await currentSnapshot(for: request, configuration: configuration,
                                                 clock: clock, wallClock: wallClock)
        let base = try await readBase(request, clock: clock, wallClock: wallClock, using: owner.activeHeaderBase)
        return try FrozenAnisetteHeaderSettings(request: request, values: overlay(base.values, saved: snapshot, request: request))
    }

    /// The private editor and protected export both require current M04 scope admission.
    /// The saved profile is independent of the status of an acquisition service.
    private static func approvedSavedHeaders(
        _ request: AnisetteHeaderRequest, configuration: any ConfigurationPort,
        owner: any AnisetteHeaderBaseReader, clock: any MonotonicClock, wallClock: @Sendable () -> Date
    ) async throws -> (snapshot: ConfigSnapshot, base: ProviderHeaderOverrides) {
        let snapshot = try await currentSnapshot(for: request, configuration: configuration,
                                                 clock: clock, wallClock: wallClock)
        let base = try await readBase(request, clock: clock, wallClock: wallClock, using: owner.approvedHeaderBase)
        return (snapshot, base.values)
    }

    public static func savedServerMetadata(
        for request: AnisetteHeaderRequest, configuration: any ConfigurationPort,
        owner: any AnisetteHeaderBaseReader, clock: any MonotonicClock, wallClock: @Sendable () -> Date
    ) async throws -> SettingStringMap {
        let approved = try await approvedSavedHeaders(request, configuration: configuration,
                                                       owner: owner, clock: clock, wallClock: wallClock)
        guard let row = approved.snapshot.setting(try SettingID("SET-114")) else {
            return try SettingStringMap(entries: [])
        }
        guard row.businessOwner == .anisette, let metadata = row.value.stringMapValue else {
            throw failure(.integrityFailure, request: request)
        }
        return metadata
    }

    public static func portableJSON(
        for request: AnisetteHeaderRequest, configuration: any ConfigurationPort,
        owner: any AnisetteHeaderBaseReader, clock: any MonotonicClock, wallClock: @Sendable () -> Date
    ) async throws -> Data {
        let approved = try await approvedSavedHeaders(request, configuration: configuration,
                                                       owner: owner, clock: clock, wallClock: wallClock)
        let values = try overlay(approved.base, saved: approved.snapshot, request: request)
        guard values.value(for: .clientInfo) != nil, values.value(for: .userAgent) != nil else {
            throw AnisetteContractFailure.unavailable(scope: request.provider)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(Dictionary(uniqueKeysWithValues:
            values.entries.map { ($0.field.rawValue, $0.value.rawValue) }))
        guard bytes.count <= maximumJSONBytes else { throw failure(.invalidInput, request: request) }
        return bytes
    }

    private static func readBase(
        _ request: AnisetteHeaderRequest, clock: any MonotonicClock, wallClock: @Sendable () -> Date,
        using read: @Sendable (AnisetteHeaderRequest) async throws -> AnisetteHeaderBase?
    ) async throws -> AnisetteHeaderBase {
        let observation: AnisetteHeaderBase?
        do {
            observation = try await read(request)
        } catch {
            throw normalize(error, request: request)
        }
        try check(request, clock: clock, now: wallClock())
        guard let base = observation else { throw AnisetteContractFailure.unavailable(scope: request.provider) }
        guard base.provider == request.provider, base.settingsID == request.settingsID,
              base.generations == request.context.generations else {
            throw AnisetteContractFailure.stale(scope: request.provider)
        }
        return base
    }

    private static func overlay(
        _ base: ProviderHeaderOverrides, saved snapshot: ConfigSnapshot, request: AnisetteHeaderRequest
    ) throws -> ProviderHeaderOverrides {
        let entries = try ProviderOverrideField.allCases.compactMap { field -> ProviderHeaderOverrides.Entry? in
            if let row = snapshot.setting(try settingID(for: field)) {
                guard row.businessOwner == .anisette, let value = row.value.stringValue else {
                    throw failure(.integrityFailure, request: request)
                }
                return try .init(field: field, value: ProviderHeaderValue(rawValue: value))
            }
            return base.value(for: field).map { .init(field: field, value: $0) }
        }
        return try ProviderHeaderOverrides(entries: entries)
    }

    public static func check(_ request: AnisetteHeaderRequest, clock: any MonotonicClock, now: Date) throws {
        if Task.isCancelled { throw failure(.cancelled, request: request) }
        if request.deadline.isExpired(at: clock.now()) || request.context.isExpired(at: now) {
            throw AnisetteContractFailure.expired(scope: request.provider)
        }
    }

    public static func normalize(_ error: any Error, request: AnisetteHeaderRequest) -> Failure {
        let baseline = failure(.backendFailure, request: request)
        return Failure.normalized(error, as: baseline.classification, operationID: baseline.operationID, scope: baseline.scope)
    }

    public static func failure(_ code: FailureCode, request: AnisetteHeaderRequest) -> Failure {
        Failure(classification: .init(domain: code == .cancelled ? .cancellation : .configuration,
            code: code, phase: .validating, retry: .newAttempt,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: request.context.operationID, scope: request.scope.identity)
    }
}
