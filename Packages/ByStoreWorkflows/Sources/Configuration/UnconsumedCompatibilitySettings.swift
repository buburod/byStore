import Foundation
import ByStoreDomain

private enum UnconsumedCompatibilityFailure {
    static func make(_ code: FailureCode, retry: RetryDisposition = .never) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .configuration,
                code: code,
                phase: .validating,
                retry: retry,
                effectCertainty: .unavailable,
                recoveryAction: code == .staleGeneration ? .repairConfiguration : .none
            )
        )
    }
}

/// Identifies how a recognized, deliberately unconsumed setting is represented in a snapshot.
/// This is descriptive metadata only; it contains no value and cannot produce an effect.
public enum UnconsumedCompatibilityRepresentation: String, Hashable, Sendable {
    /// The value is already a typed CFG-v1 row, but has no active business behavior here.
    case typedSetting
    /// An exact accepted legacy alias or canonical identifier is retained in the compatibility map.
    case retainedLegacyEntry
    /// A recognized key appears in a scope that its setting does not own, so it remains opaque.
    case retainedOutOfScopeEntry
}

/// A value-free description of one recognized compatibility setting.
public struct UnconsumedCompatibilitySetting: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let id: SettingID
    public let representation: UnconsumedCompatibilityRepresentation

    /// The recognized value is preserved by `sourceSnapshot`; it is not made effective by this view.
    public var isActive: Bool { false }

    public var explanation: String {
        "Retained for compatibility only; no active behavior is provided."
    }

    fileprivate init(id: SettingID, representation: UnconsumedCompatibilityRepresentation) {
        self.id = id
        self.representation = representation
    }

    public var description: String { "UnconsumedCompatibilitySetting(<redacted>)" }
    public var debugDescription: String { description }
}

/// Read-only result for the two legacy settings that have no active business consumer.
/// The original immutable snapshot is returned unchanged so existing M02 storage and round-trip
/// code remains the sole authority for preserving values. This result has no commit, projection,
/// owner-transition, or effect-dispatch operation.
public struct UnconsumedCompatibilitySettingsResult: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let sourceSnapshot: ConfigSnapshot
    public let scope: SettingScope
    public let revision: ConfigurationRevision
    public let settings: [UnconsumedCompatibilitySetting]
    /// Number of unrelated opaque compatibility entries, without exposing their keys or values.
    public let unrelatedCompatibilityEntryCount: Int

    fileprivate init(
        sourceSnapshot: ConfigSnapshot,
        settings: [UnconsumedCompatibilitySetting],
        unrelatedCompatibilityEntryCount: Int
    ) {
        self.sourceSnapshot = sourceSnapshot
        self.scope = sourceSnapshot.scope
        self.revision = sourceSnapshot.revision
        self.settings = settings.sorted {
            if $0.id != $1.id { return $0.id.rawValue < $1.id.rawValue }
            return $0.representation.rawValue < $1.representation.rawValue
        }
        self.unrelatedCompatibilityEntryCount = unrelatedCompatibilityEntryCount
    }

    public var description: String { "UnconsumedCompatibilitySettingsResult(<redacted>)" }
    public var debugDescription: String { description }
}

/// Read-only classification for SET-011 and SET-037. Public inspection obtains its snapshot
/// through M02's ConfigurationPort, whose CON-M02 contract requires complete active-schema
/// validation before returning a snapshot. The workflow never accepts caller-supplied raw snapshots,
/// duplicates M02 schema validation, migrates data, mutates a snapshot, creates an owner projection,
/// or applies a plan.
public enum UnconsumedCompatibilitySettings {
    public static let schemaVersion = SettingSchema.v1Version

    private static let anisetteListIdentifier = "SET-011"
    private static let freeAccountDeletionIdentifier = "SET-037"

    /// Inspects the exact M02 snapshot for one scope and expected revision. Implementations of
    /// ConfigurationPort must uphold CON-M02's full-snapshot integrity contract.
    public static func inspect(
        configuration: any ConfigurationPort,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) async throws -> UnconsumedCompatibilitySettingsResult {
        let snapshot = try await configuration.snapshot(expectedScope)
        return try classifyValidatedSnapshot(
            snapshot: snapshot,
            expectedScope: expectedScope,
            expectedRevision: expectedRevision
        )
    }

    /// Pure classifier for snapshots already admitted by M02. Internal visibility prevents
    /// external callers from bypassing the ConfigurationPort read boundary.
    static func classifyValidatedSnapshot(
        snapshot: ConfigSnapshot,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) throws -> UnconsumedCompatibilitySettingsResult {
        guard snapshot.scope == expectedScope,
              snapshot.revision == expectedRevision else {
            throw UnconsumedCompatibilityFailure.make(.staleGeneration, retry: .newAttempt)
        }
        guard snapshot.schemaVersion == schemaVersion else {
            throw UnconsumedCompatibilityFailure.make(.invalidInput)
        }

        let descriptors = try supportedDescriptors()
        let descriptorsByID = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.id, $0) })
        var entriesByExactKey: [String: SettingDescriptor] = [:]
        for descriptor in descriptors {
            entriesByExactKey[descriptor.id.rawValue] = descriptor
            for alias in descriptor.aliases {
                entriesByExactKey[alias] = descriptor
            }
        }

        var found: [UnconsumedCompatibilitySetting] = []
        var seenLegacyIDs = Set<SettingID>()
        for row in snapshot.settings {
            guard let descriptor = descriptorsByID[row.identity.id] else { continue }
            let identity = row.identity
            guard row.businessOwner == descriptor.businessOwner,
                  descriptor.scopes.contains(snapshot.scope.kind),
                  descriptor.accepts(identity, action: .set(row.value)) == nil,
                  (try? descriptor.normalizedValue(row.value)) == row.value else {
                throw UnconsumedCompatibilityFailure.make(.invalidInput)
            }
            found.append(UnconsumedCompatibilitySetting(id: row.identity.id, representation: .typedSetting))
        }

        var unrelatedCount = 0
        for entry in snapshot.compatibilityEntries {
            guard let descriptor = entriesByExactKey[entry.legacyKey] else {
                unrelatedCount += 1
                continue
            }
            guard seenLegacyIDs.insert(descriptor.id).inserted else {
                // Two legacy spellings for the same setting are ambiguous. A typed row and a
                // retained legacy value are distinct stores and may coexist after normalization;
                // neither is selected as a replacement for the other.
                throw UnconsumedCompatibilityFailure.make(.invalidInput)
            }
            guard descriptor.scopes.contains(snapshot.scope.kind) else {
                found.append(UnconsumedCompatibilitySetting(
                    id: descriptor.id, representation: .retainedOutOfScopeEntry
                ))
                continue
            }

            let identity = SettingIdentity(id: descriptor.id, scope: snapshot.scope)
            guard descriptor.accepts(identity, action: .set(entry.value)) == nil,
                  (try? descriptor.normalizedValue(entry.value)) == entry.value else {
                throw UnconsumedCompatibilityFailure.make(.invalidInput)
            }
            found.append(UnconsumedCompatibilitySetting(id: descriptor.id, representation: .retainedLegacyEntry))
        }

        return UnconsumedCompatibilitySettingsResult(
            sourceSnapshot: snapshot,
            settings: found,
            unrelatedCompatibilityEntryCount: unrelatedCount
        )
    }

    private static func supportedDescriptors() throws -> [SettingDescriptor] {
        let requestedIDs = [anisetteListIdentifier, freeAccountDeletionIdentifier]
        let ids = try requestedIDs.map(SettingID.init)
        let available = try ProviderSettings.configurationDescriptors()
            + M05Settings.configurationDescriptors()
        let descriptors = ids.compactMap { id in available.first { $0.id == id } }
        guard descriptors.count == ids.count,
              Set(descriptors.map(\.id)).count == ids.count else {
            throw UnconsumedCompatibilityFailure.make(.invariantViolation)
        }
        return descriptors
    }
}
