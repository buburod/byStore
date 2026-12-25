@_spi(BoundedInput) @_spi(ProviderRegistryTransfer) import ByStoreDomain
import Foundation

/// M04's scoped header operations use the existing M02 writer and owner transition plan.
public struct AnisetteHeaderCustomization: Sendable {
    private let configuration: ConfigurationService
    private let owner: any AnisetteHeaderBaseReader
    private let clock: any MonotonicClock
    private let wallClock: any ConfigurationWorkflowClock

    public init(
        configuration: ConfigurationService, owner: any AnisetteHeaderBaseReader,
        clock: any MonotonicClock, wallClock: any ConfigurationWorkflowClock = SystemConfigurationWorkflowClock()
    ) {
        self.configuration = configuration
        self.owner = owner
        self.clock = clock
        self.wallClock = wallClock
    }

    /// Imports a portable SideStore object. Omitted optional fields clear the saved override.
    /// The returned plan still requires normal M02 authorization before the owner can apply it.
    public func previewImport(_ bytes: Data, for request: AnisetteHeaderRequest) async throws -> ChangePlan {
        try AnisetteHeaderSettings.check(request, clock: clock, now: wallClock.now())
        let overrides = try Self.parsePortableJSON(bytes, request: request)
        return try await preview(overrides, replacing: true, request: request)
    }

    /// Reads the exact saved SET-114 map for the private editor.
    public func serverHeaderMetadata(for request: AnisetteHeaderRequest) async throws -> SettingStringMap {
        try await AnisetteHeaderSettings.savedServerMetadata(for: request, configuration: configuration,
            owner: owner, clock: clock, wallClock: wallClock.now)
    }

    /// The saved server metadata is a distinct source. Only this explicit action transfers
    /// its recognized values to the override candidate, leaving other overrides intact.
    public func previewServerHeaderAdoption(for request: AnisetteHeaderRequest) async throws -> ChangePlan {
        let metadata = try await serverHeaderMetadata(for: request)
        let overrides = try ProviderSettings.serverHeaderOverrides(SettingValue(stringMap: metadata))
        guard !overrides.entries.isEmpty else { throw AnisetteHeaderSettings.failure(.unavailable, request: request) }
        return try await preview(overrides, replacing: false, request: request)
    }

    public func freeze(for request: AnisetteHeaderRequest) async throws -> FrozenAnisetteHeaderSettings {
        try await AnisetteHeaderSettings.freeze(request, configuration: configuration,
                                                owner: owner, clock: clock, wallClock: wallClock.now)
    }

    @_spi(ProviderRegistryTransfer) public func exportProtected(
        _ request: AnisetteHeaderRequest, operation: OperationIdentity, protection: ExportProtection,
        transfer: any ProtectedAnisetteHeaderTransfer
    ) async throws -> ExportLease {
        try AnisetteHeaderSettings.check(request, clock: clock, now: wallClock.now())
        guard operation.operationID == request.context.operationID,
              protection.owner == .anisette, protection.purpose == .anisetteHeaderExport,
              protection.format == .anisetteHeaderConfiguration, protection.mode == .encrypted else {
            throw AnisetteHeaderSettings.failure(.userRejected, request: request)
        }
        try protection.validate(operation: operation, scope: request.scope.identity,
                                generations: request.context.generations, at: clock.now())
        do {
            return try await transfer.prepareHeaderExport(request, operation: operation, protection: protection)
        } catch {
            throw AnisetteHeaderSettings.normalize(error, request: request)
        }
    }

    private func preview(
        _ overrides: ProviderHeaderOverrides, replacing: Bool, request: AnisetteHeaderRequest
    ) async throws -> ChangePlan {
        let changes = try ProviderOverrideField.allCases.compactMap { field -> SettingChange? in
            let identity = SettingIdentity(id: try AnisetteHeaderSettings.settingID(for: field),
                                           scope: request.scope)
            if let value = overrides.value(for: field) {
                return .set(try SettingValue(string: value.rawValue), for: identity)
            }
            return replacing ? .reset(identity) : nil
        }
        let draft = try ConfigDraft(scope: request.scope, baseSnapshotID: request.settingsID,
                                    context: request.context, changes: changes)
        let plan = try await configuration.preview(draft, expectedRevision: request.settingsID.revision.rawValue)
        try AnisetteHeaderSettings.check(request, clock: clock, now: wallClock.now())
        return plan
    }

    private static func parsePortableJSON(
        _ bytes: Data, request: AnisetteHeaderRequest
    ) throws -> ProviderHeaderOverrides {
        let invalid = AnisetteHeaderSettings.failure(.invalidInput, request: request)
        guard BoundedJSONMembers.accepts(bytes, maximumBytes: AnisetteHeaderSettings.maximumJSONBytes,
                                        maximumArrayCount: 1, maximumMembers: ProviderHeaderOverrides.maximumOverrideCount),
              let object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else {
            throw invalid
        }
        var seen = Set<ProviderOverrideField>()
        let entries = try object.compactMap { key, raw -> ProviderHeaderOverrides.Entry? in
            guard let field = portableField(key), seen.insert(field).inserted else { throw invalid }
            if raw is NSNull, field != .clientInfo, field != .userAgent { return nil }
            guard let string = raw as? String, let value = try? ProviderHeaderValue(rawValue: string) else { throw invalid }
            return .init(field: field, value: value)
        }
        guard let overrides = try? ProviderHeaderOverrides(entries: entries),
              overrides.value(for: .clientInfo) != nil, overrides.value(for: .userAgent) != nil else {
            throw invalid
        }
        return overrides
    }

    private static func portableField(_ key: String) -> ProviderOverrideField? {
        if let field = ProviderOverrideField(rawValue: key) { return field }
        switch key {
        case "client_info": return .clientInfo
        case "user_agent": return .userAgent
        case "custom_device_id", "deviceUniqueIdentifier": return .customDeviceID
        case "custom_local_user_id", "localUserID": return .customLocalUserID
        case "custom_locale", "locale": return .customLocale
        case "custom_time_zone", "timeZone": return .customTimeZone
        case "custom_xcode_version", "xcodeVersion": return .customXcodeVersion
        case "custom_serial_number", "serialNumber": return .customSerialNumber
        case "custom_routing_info", "routingInfo": return .customRoutingInfo
        default: return nil
        }
    }
}
