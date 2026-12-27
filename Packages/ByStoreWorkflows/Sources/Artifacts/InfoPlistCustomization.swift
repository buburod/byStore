@_spi(BoundedInput) import ByStoreDomain
import CryptoKit
import Foundation

public enum InfoPlistEditorPresentation: Hashable, Sendable {
    case sheet
    case dialog
}

/// Resolves scoped saved and explicitly edited plist values into the existing M08 plan.
/// The M01 presentation preference is consulted only when an editor is needed.
public enum InfoPlistCustomization {
    public static func editorPresentation(
        configuration: M08FrozenJobConfiguration, context: FrozenContext, isStoreUpdate: Bool,
        from port: any ConfigurationPort
    ) async throws -> InfoPlistEditorPresentation? {
        guard configuration.scope.identity.installationID == context.scope.installationID,
              configuration.revision == context.configurationRevision else {
            throw failure(.staleGeneration, context: context)
        }
        guard !isStoreUpdate, configuration.configuration.customizeInfoPlist,
              context.interactionPolicy == .foreground else { return nil }
        if Task.isCancelled { throw failure(.cancelled, context: context) }
        let snapshot: ConfigSnapshot
        do { snapshot = try await port.snapshot(configuration.scope) }
        catch let failure as Failure { throw failure }
        catch { throw failure(error is CancellationError ? .cancelled : .unavailable, context: context) }
        if Task.isCancelled { throw failure(.cancelled, context: context) }
        guard snapshot.scope == configuration.scope, snapshot.schemaVersion == M01Settings.configurationSchemaVersion else {
            throw failure(.staleGeneration, context: context)
        }
        let id = try SettingID("SET-040")
        let registry = try M01Settings.configurationRegistry()
        guard let descriptor = registry.descriptor(for: id) else { throw failure(.invariantViolation, context: context) }
        let value: SettingValue
        if let row = snapshot.setting(id) {
            guard row.identity.scope == configuration.scope, row.businessOwner == descriptor.businessOwner,
                  (try? descriptor.normalizedValue(row.value)) == row.value else {
                throw failure(.invalidInput, context: context)
            }
            value = row.value
        } else {
            guard case .value(let defaultValue) = descriptor.effectiveDefault else {
                throw failure(.invariantViolation, context: context)
            }
            value = defaultValue
        }
        guard let sheet = value.booleanValue else { throw failure(.invalidInput, context: context) }
        return sheet ? .sheet : .dialog
    }

    /// Retained overrides reapply on update without prompting. Explicit edits must refer to
    /// the current graph. A retained entry for a removed extension remains stored and inert.
    public static func plan(
        stage: StageLease, manifest: BundleManifest, context: FrozenContext,
        saved: M08ApplicationConfiguration?, edited: [M08PropertyListOverride]?,
        revision: UInt64, at now: MonotonicInstant
    ) throws -> CustomizationPlan {
        try stage.validate(operation: stage.operation, context: context, at: now)
        guard stage.manifestID == manifest.id, stage.source.id == manifest.artifactID,
              saved.map({ $0.scope.identity == context.scope }) ?? true else {
            throw failure(.staleGeneration, context: context)
        }
        let overrides = edited ?? saved?.propertyListOverrides ?? []
        guard overrides.count <= BundleManifest.maximumTargets,
              Set(overrides.map(\.bundleIdentifier)).count == overrides.count else {
            throw failure(.invalidInput, context: context)
        }
        let targets = Dictionary(uniqueKeysWithValues: manifest.targets.compactMap { target in
            target.originalBundleID.map { ($0, target) }
        })
        var applicable: [(BundleRelativePath, M08PropertyListOverride)] = []
        for override in overrides {
            guard let target = targets[override.bundleIdentifier], target.kind != .nestedCode else {
                if edited != nil { throw failure(.invalidInput, context: context) }
                continue
            }
            if override.values.isEmpty { continue }
            applicable.append((target.path, override))
        }
        applicable.sort { $0.0.rawValue.utf8.lexicographicallyPrecedes($1.0.rawValue.utf8) }
        let changes = applicable.map { CustomizationChange.applyPropertyList(target: $0.0, override: $0.1) }
        // Validate the full plan before serialization so the authoritative aggregate bound
        // also applies to a fresh editor result.
        let empty = try SHA256Digest(bytes: Data(repeating: 0, count: 32))
        _ = try CustomizationPlan(operation: stage.operation, manifest: manifest, revision: revision,
            digest: .init(digest: empty), changes: changes)
        var hash = SHA256()
        func appendFrame(_ value: Data) {
            var length = UInt64(value.count).bigEndian
            withUnsafeBytes(of: &length) { hash.update(bufferPointer: $0) }
            hash.update(data: value)
        }
        appendFrame(Data("byStore Info.plist customization v1".utf8))
        appendFrame(manifest.id.digest.bytes)
        appendFrame(Data(stage.operation.operationID.rawValue.uuidString.utf8))
        appendFrame(Data(stage.operation.attemptID.rawValue.uuidString.utf8))
        appendFrame(Data(String(revision).utf8))
        appendFrame(Data(String(context.configurationRevision.rawValue).utf8))
        for (path, override) in applicable {
            appendFrame(Data(path.rawValue.utf8))
            appendFrame(try override.serializedCustomizationValues())
        }
        let digest = try SHA256Digest(bytes: Data(hash.finalize()))
        return try CustomizationPlan(operation: stage.operation, manifest: manifest, revision: revision,
            digest: .init(digest: digest), changes: changes)
    }

    private static func failure(_ code: FailureCode, context: FrozenContext) -> Failure {
        Failure(classification: .init(domain: code == .cancelled ? .cancellation : .artifact, code: code, phase: .customized,
            retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: context.operationID, scope: context.scope)
    }
}
